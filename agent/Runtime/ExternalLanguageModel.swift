//
//  ExternalLanguageModel.swift
//  agent
//

import Foundation
import FoundationModels

/// Native macOS 27 `FoundationModels.LanguageModel` conformance for all external & local providers
/// (Claude, Gemini, OpenAI, Ollama, LM Studio, MLX Server, OpenRouter, and custom OpenAI-compatible APIs).
///
/// Allows every provider in the app to run inside Apple's single unified `LanguageModelSession`,
/// preserving `Transcript` continuity across mid-conversation model switches.
nonisolated struct ExternalLanguageModel: LanguageModel {
    typealias Executor = ExternalLanguageModelExecutor

    let capabilities: LanguageModelCapabilities
    let executorConfiguration: ExternalLanguageModelExecutor.Configuration

    init(
        kind: ProviderKind,
        providerName: String,
        baseURL: String,
        modelID: String,
        keychainAccount: String?
    ) {
        self.capabilities = LanguageModelCapabilities([])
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
/// requests and transcripts to `ProviderClient` SSE streaming.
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

        let stream = ProviderClient.stream(
            kind: config.kind,
            providerName: config.providerName,
            baseURL: config.baseURL,
            modelID: config.modelID,
            apiKey: apiKey,
            history: history
        )

        for try await delta in stream {
            try Task.checkCancellation()
            guard !delta.isEmpty else { continue }
            let estimatedTokens = max(1, delta.count / 4)
            await channel.send(
                .response(action: .appendText(delta, tokenCount: estimatedTokens))
            )
        }
    }

    private static func extractChatTurns(from transcript: Transcript) -> [ChatTurn] {
        var turns: [ChatTurn] = []
        for entry in transcript {
            switch entry {
            case .prompt(let prompt):
                let text = extractText(from: prompt.segments)
                if !text.isEmpty {
                    turns.append(ChatTurn(role: "user", content: text))
                }
            case .response(let response):
                let text = extractText(from: response.segments)
                if !text.isEmpty {
                    turns.append(ChatTurn(role: "assistant", content: text))
                }
            case .instructions, .toolCalls, .toolOutput, .reasoning, .data:
                continue
            @unknown default:
                continue
            }
        }
        return turns
    }

    private static func extractText(from segments: [Transcript.Segment]) -> String {
        segments.compactMap { segment -> String? in
            switch segment {
            case .text(let textSegment):
                return textSegment.content
            case .structure, .attachment:
                return nil
            @unknown default:
                return nil
            }
        }.joined(separator: "\n")
    }
}
