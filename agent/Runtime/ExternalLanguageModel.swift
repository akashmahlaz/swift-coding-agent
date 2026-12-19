//
//  ExternalLanguageModel.swift
//  agent
//

import Foundation
import FoundationModels

/// Native macOS 27 `FoundationModels.LanguageModel` conformance for all external & local providers
/// (Claude, Gemini, OpenAI, Ollama, LM Studio, MLX Server, OpenRouter, and 200+ OpenAI-compatible APIs).
///
/// Declares `.vision`, `.toolCalling`, and `.reasoning` capabilities so Apple's unified
/// `LanguageModelSession` routes multimodal `Attachment` segments, native `FoundationModels.Tool`
/// invocations, and live `.reasoning` / `Usage` events directly through `ExternalLanguageModelExecutor`.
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
        self.capabilities = LanguageModelCapabilities([.vision, .toolCalling, .reasoning])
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
/// requests, multimodal `Attachment` segments, native `Tool` definitions/calls, live `.reasoning`
/// streams, `Usage` telemetry, and `URLSessionTaskMetrics` to `ProviderClient` SSE streaming.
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

        // Unbounded execution: never abort mid-task on step count or tool retries.
        // The model runs continuously until it emits a final answer or the user cancels.

        let toolCallingMode: ProviderToolCallingMode = {
            switch request.generationOptions.toolCallingMode?.kind {
            case .required: return .required
            case .disallowed: return .disallowed
            case .allowed, .none: return .allowed
            @unknown default: return .allowed
            }
        }()

        let tools: [ProviderToolDefinition] = toolCallingMode == .disallowed
            ? []
            : request.enabledToolDefinitions.map { def in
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
            tools: tools,
            toolCallingMode: toolCallingMode
        )

        for try await event in stream {
            try Task.checkCancellation()
            switch event {
            case .networkCallStarted(let id, let host, let path):
                ExecutionTraceBus.shared.emit(.networkCallStarted(id: id, host: host, path: path))

            case .networkConnected(let metrics):
                ExecutionTraceBus.shared.emit(.networkConnected(metrics))

            case .networkMetricsCompleted(let metrics):
                ExecutionTraceBus.shared.emit(.networkMetricsCompleted(metrics))

            case .reasoning(let delta):
                guard !delta.isEmpty else { continue }
                let estimatedTokens = max(1, delta.count / 4)
                await channel.send(
                    .reasoning(action: .appendText(delta, tokenCount: estimatedTokens))
                )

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

            case .usage(let input, let cachedInput, let output, let reasoning):
                await channel.send(
                    .response(
                        action: .updateUsage(
                            input: .init(totalTokenCount: input, cachedTokenCount: cachedInput),
                            output: .init(totalTokenCount: output, reasoningTokenCount: reasoning)
                        )
                    )
                )
            }
        }
    }

    private static func extractChatTurns(from transcript: Transcript) -> [ChatTurn] {
        // KV-Cache-Safe Batched Observation Masking (JetBrains Research / SWE-agent):
        // 1. Keep at least the latest M=10 tool outputs completely verbatim.
        // 2. Quantize the compaction boundary to batches of N=8 so the masked prefix stays
        //    byte-identical across 8 consecutive tool calls (preserving ~95%+ prompt KV-cache hits).
        // 3. Deduplicate superseded older `read_file` outputs ONLY behind the quantized cutoff.
        let entries = Array(transcript)
        let toolOutputIndices = entries.indices.filter { idx in
            if case .toolOutput = entries[idx] { return true }
            return false
        }
        let minVerbatimOutputs = 10
        let batchQuantum = 8
        let rawCompactCount = max(0, toolOutputIndices.count - minVerbatimOutputs)
        let quantizedCompactCount = (rawCompactCount / batchQuantum) * batchQuantum
        let fullOutputCutoffIndex: Int = quantizedCompactCount > 0
            ? toolOutputIndices[quantizedCompactCount]
            : 0

        // Track the latest read_file output index per canonical file path
        var latestReadIndexByPath: [String: Int] = [:]
        for idx in toolOutputIndices {
            if case .toolOutput(let output) = entries[idx], output.toolName == "read_file" {
                let (rawText, _) = extractContent(from: output.segments)
                if let pathKey = extractReadFilePathKey(from: rawText) {
                    latestReadIndexByPath[pathKey] = idx
                }
            }
        }

        var turns: [ChatTurn] = []
        for (idx, entry) in entries.enumerated() {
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
                let (rawText, _) = extractContent(from: output.segments)
                let content: String
                if idx < fullOutputCutoffIndex,
                   output.toolName == "read_file",
                   let pathKey = extractReadFilePathKey(from: rawText),
                   let latestIdx = latestReadIndexByPath[pathKey],
                   idx < latestIdx {
                    content = "[Superseded earlier read of \(pathKey) — latest contents appear below]"
                } else if idx < fullOutputCutoffIndex && rawText.count > 1_200 {
                    let head = String(rawText.prefix(500))
                    let tail = String(rawText.suffix(350))
                    content = "\(head)\n… [Masked \(rawText.count - 850) middle chars from earlier \(output.toolName) output] …\n\(tail)"
                } else {
                    content = rawText
                }
                turns.append(
                    ChatTurn(
                        role: "tool",
                        content: content,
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

    private static func extractReadFilePathKey(from rawText: String) -> String? {
        guard rawText.hasPrefix("File: ") else { return nil }
        let firstLine = rawText.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
        let rest = String(firstLine.dropFirst("File: ".count))
        if let spaceIdx = rest.firstIndex(of: " ") {
            return String(rest[..<spaceIdx])
        }
        return rest.isEmpty ? nil : rest
    }
}
