//
//  ExternalLanguageModel.swift
//  agent
//

import Foundation
import FoundationModels

/// Native macOS 27 `FoundationModels.LanguageModel` conformance for all external & local providers
/// (Claude, Gemini, OpenAI, Ollama, LM Studio, MLX Server, OpenRouter, and 200+ OpenAI-compatible APIs).
///
/// Declares `.vision` capability so Apple's unified `LanguageModelSession` routes `Attachment`
/// image segments and native `FoundationModels.Tool` calls directly into `ExternalLanguageModelExecutor`.
nonisolated struct ExternalLanguageModel: LanguageModel, Equatable {
    typealias Executor = ExternalLanguageModelExecutor

    let capabilities: LanguageModelCapabilities
    let executorConfiguration: ExternalLanguageModelExecutor.Configuration

    static func == (lhs: ExternalLanguageModel, rhs: ExternalLanguageModel) -> Bool {
        lhs.executorConfiguration == rhs.executorConfiguration
    }

    init(
        kind: ProviderKind,
        providerName: String,
        baseURL: String,
        modelID: String,
        keychainAccount: String?
    ) {
        self.capabilities = LanguageModelCapabilities([.vision])
        self.executorConfiguration = ExternalLanguageModelExecutor.Configuration(
            kind: kind,
            providerName: providerName,
            baseURL: baseURL,
            modelID: modelID,
            keychainAccount: keychainAccount
        )
    }
}

/// Native macOS 27 `FoundationModels.LanguageModelExecutor` that bridges `LanguageModelSession`
/// requests, multimodal `Attachment` segments, native `Tool` definitions/calls, and transcripts
/// to `ProviderClient` SSE streaming.
nonisolated struct ExternalLanguageModelExecutor: LanguageModelExecutor {
    struct Configuration: Hashable, Sendable {
        let kind: ProviderKind
        let providerName: String
        let baseURL: String
        let modelID: String
        let keychainAccount: String?
    }

    typealias Model = ExternalLanguageModel

    private let configuration: Configuration

    init(configuration: Configuration) throws {
        self.configuration = configuration
    }

    nonisolated(nonsending) func respond(
        to request: LanguageModelExecutorGenerationRequest,
        model: ExternalLanguageModel,
        streamingInto channel: LanguageModelExecutorGenerationChannel
    ) async throws {
        let config = model.executorConfiguration
        let apiKey = config.keychainAccount.flatMap { KeychainService.read(for: $0) }
        let history = Self.extractChatTurns(from: request.transcript)
        let tools: [ProviderToolDefinition] = request.enabledToolDefinitions.map { def in
            ProviderToolDefinition(
                name: def.name,
                description: def.description,
                parametersJSON: AgentToolRegistry.parametersJSONObject(for: def)
            )
        }

        let stream = ProviderClient.stream(
            kind: config.kind,
            providerName: config.providerName,
            baseURL: config.baseURL,
            modelID: config.modelID,
            apiKey: apiKey,
            history: history,
            tools: tools
        )

        for try await event in stream {
            try Task.checkCancellation()
            switch event {
            case .text(let delta):
                guard !delta.isEmpty else { continue }
                let estimatedTokens = max(1, delta.count / 4)
                await channel.send(
                    .response(action: .appendText(delta, tokenCount: estimatedTokens))
                )

            case .toolCall(let id, let name, let argsDelta):
                let estimatedTokens = max(1, argsDelta.count / 4)
                await channel.send(
                    .toolCalls(
                        action: .toolCall(
                            id: id,
                            name: name,
                            action: .appendArguments(argsDelta, tokenCount: estimatedTokens)
                        )
                    )
                )
            }
        }
    }

    private static func extractChatTurns(from transcript: Transcript) -> [ChatTurn] {
        var turns: [ChatTurn] = []
        for entry in transcript {
            switch entry {
            case .prompt(let prompt):
                let (text, images) = extractContent(from: prompt.segments)
                if !text.isEmpty || !images.isEmpty {
                    turns.append(ChatTurn(role: "user", content: text, images: images))
                }
            case .response(let response):
                let (text, images) = extractContent(from: response.segments)
                if !text.isEmpty || !images.isEmpty {
                    turns.append(ChatTurn(role: "assistant", content: text, images: images))
                }
            case .toolCalls(let calls):
                let mapped: [ChatToolCall] = calls.map { call in
                    ChatToolCall(
                        id: call.id,
                        name: call.toolName,
                        argumentsJSON: call.arguments.jsonString
                    )
                }
                if !mapped.isEmpty {
                    turns.append(ChatTurn(role: "assistant", content: "", toolCalls: mapped))
                }
            case .toolOutput(let output):
                let (text, _) = extractContent(from: output.segments)
                turns.append(
                    ChatTurn(
                        role: "tool",
                        content: text,
                        toolCallID: output.id,
                        toolName: output.toolName
                    )
                )
            case .instructions, .reasoning, .data:
                continue
            @unknown default:
                continue
            }
        }
        return turns
    }

    private static func extractContent(from segments: [Transcript.Segment]) -> (String, [ChatImagePayload]) {
        var textParts: [String] = []
        var images: [ChatImagePayload] = []

        for segment in segments {
            switch segment {
            case .text(let textSegment):
                textParts.append(textSegment.content)
            case .attachment(let attachmentSegment):
                switch attachmentSegment.content {
                case .image(let imageAttachment):
                    if let jpeg = ImageAttachmentCodec.encodeJPEG(imageAttachment.cgImage) {
                        images.append(
                            ChatImagePayload(
                                mimeType: "image/jpeg",
                                base64: jpeg.base64EncodedString()
                            )
                        )
                    }
                case .data:
                    continue
                @unknown default:
                    continue
                }
            case .structure(let structured):
                textParts.append(structured.content.jsonString)
            @unknown default:
                continue
            }
        }

        return (textParts.joined(separator: "\n"), images)
    }
}
