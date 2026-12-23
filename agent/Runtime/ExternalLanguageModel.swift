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
        let isChatGPTPlan = (config.kind == .openAI && config.providerName == ChatGPTAuthService.chatGPTProviderName)

        var apiKey: String?
        if isChatGPTPlan {
            apiKey = await ChatGPTAuthService.shared.ensureFreshAccessToken(
                forProviderAccount: config.keychainAccount,
                forceRefresh: false
            )
        } else {
            apiKey = config.keychainAccount.flatMap { KeychainService.read(for: $0) }
        }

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

        let (rawHistory, stats) = Self.extractChatTurnsWithStats(
            from: request.transcript,
            kind: config.kind,
            baseURL: config.baseURL,
            modelID: config.modelID
        )
        let history = Self.sanitizeChatTurns(rawHistory)
        SessionContextTelemetry.shared.record(
            estimatedContextTokens: stats.estimatedTokens,
            maskedToolOutputs: stats.maskedOutputs,
            compactedTurns: stats.compactedTurns,
            activeToolSchemaCount: tools.count
        )

        let initialReasoningEffort: ProviderReasoningEffort? = {
            switch request.contextOptions.reasoningLevel {
            case .light: return .low
            case .moderate: return .medium
            case .deep: return .high
            case .custom(let raw):
                return ProviderReasoningEffort(rawValue: raw.lowercased()) ?? .medium
            case .none:
                return nil
            @unknown default:
                return .medium
            }
        }()

        let replayKey = "\(config.kind)|\(config.baseURL)|\(config.modelID)"
        let replayIsBound = config.kind == .anthropic && ProviderClient.claudeThinking(modelID: config.modelID) == .adaptive
        var fingerprintSeed = HistoryFingerprint()
        for tool in tools.sorted(by: { $0.name < $1.name }) {
            fingerprintSeed.add(tool.name)
            fingerprintSeed.add(tool.description)
            let schema = (try? JSONSerialization.data(withJSONObject: tool.parametersJSON, options: [.sortedKeys])) ?? Data()
            fingerprintSeed.add(String(decoding: schema, as: UTF8.self))
        }

        var activeHistory = history
        var activeReasoningEffort = initialReasoningEffort
        var didRetry401 = false
        var didRetryWithoutReplay = false
        var didRetrySmaller = false
        var didRetryWithoutReasoning = false
        var didRetry400Clean = false
        var transientAttempt = 0
        var continuations = 0

        // One response entry for the whole answer, however many requests it takes to finish it.
        let responseEntryID = "resp-\(UUID().uuidString)"
        var finishedText = ""

        while true {
            var text = ""
            var toolCalls: [(id: String, name: String, arguments: String)] = []
            var toolBytes = 0
            var announcedToolBytes = 0
            var wasTruncated = false
            var emittedReasoning = false
            var receivedAnything = false
            var currentCallID = UUID()
            var sealedBlocks: [String] = []
            var latestUsage: (input: Int, cachedInput: Int, output: Int, reasoning: Int)? = nil

            let (sendable, fingerprint) = ReasoningReplay.filter(
                activeHistory, model: replayKey, boundToHistory: replayIsBound, seed: fingerprintSeed
            )
            let stream = ProviderClient.stream(
                kind: config.kind,
                providerName: config.providerName,
                baseURL: config.baseURL,
                modelID: config.modelID,
                apiKey: apiKey,
                history: sendable,
                tools: tools,
                toolCallingMode: toolCallingMode,
                reasoningEffort: activeReasoningEffort
            )

            do {
                for try await event in stream {
                    try Task.checkCancellation()
                    switch event {
                    case .networkCallStarted(let id, let host, let path):
                        currentCallID = id
                        ExecutionTraceBus.shared.emit(.networkCallStarted(id: id, host: host, path: path))

                    case .networkConnected(let metrics):
                        ExecutionTraceBus.shared.emit(.networkConnected(metrics))

                    case .networkMetricsCompleted(let metrics):
                        ExecutionTraceBus.shared.emit(.networkMetricsCompleted(metrics))

                    case .reasoning(let delta):
                        guard !delta.isEmpty else { continue }
                        receivedAnything = true
                        emittedReasoning = true
                        ExecutionTraceBus.shared.emit(.reasoningDelta(callID: currentCallID, delta: delta))
                        await channel.send(
                            .reasoning(
                                entryID: Self.reasoningEntryID(currentCallID),
                                action: .appendText(delta, tokenCount: max(1, delta.count / 4))
                            )
                        )

                    case .reasoningBlock(let json):
                        receivedAnything = true
                        emittedReasoning = true
                        sealedBlocks.append(json)
                        let replay = ReasoningReplay(model: replayKey, fingerprint: fingerprint, blocks: sealedBlocks)
                        if let data = try? JSONEncoder().encode(replay) {
                            await channel.send(
                                .reasoning(
                                    entryID: Self.reasoningEntryID(currentCallID),
                                    action: .updateSignature(data, tokenCount: 0)
                                )
                            )
                        }

                    case .text(let delta):
                        guard !delta.isEmpty else { continue }
                        receivedAnything = true
                        text += delta
                        await channel.send(
                            .response(
                                entryID: responseEntryID,
                                action: .appendText(delta, tokenCount: max(1, delta.count / 4))
                            )
                        )

                    case .toolCall(let id, let name, let argsDelta):
                        // Held back until the answer is complete, so a dropped connection can be retried
                        // and a half-written call never runs.
                        receivedAnything = true
                        if let last = toolCalls.lastIndex(where: { $0.id == id }) {
                            toolCalls[last].arguments += argsDelta
                        } else {
                            toolCalls.append((id, name, argsDelta))
                            announcedToolBytes = -2_048
                        }
                        toolBytes += argsDelta.utf8.count
                        if toolBytes - announcedToolBytes >= 2_048 {
                            announcedToolBytes = toolBytes
                            let size = toolBytes >= 1_024 ? " · \(toolBytes / 1_024) KB" : ""
                            ExecutionTraceBus.shared.emit(
                                .toolProgress(toolName: "", target: "", statusLine: "Preparing \(name)\(size)…")
                            )
                        }

                    case .truncated:
                        wasTruncated = true

                    case .usage(let input, let cachedInput, let output, let reasoning):
                        // Sent once at the end: the channel hands events over one at a time, so usage in the
                        // middle of a stream stalls it and can create empty response entries.
                        latestUsage = (input, cachedInput, output, reasoning)
                    }
                }
                try Task.checkCancellation()

                if wasTruncated {
                    toolCalls.removeAll { !Self.isJSONObject($0.arguments) }
                    if toolCalls.isEmpty, receivedAnything, continuations < 4 {
                        continuations += 1
                        finishedText += text
                        if !text.isEmpty { activeHistory.append(ChatTurn(role: "assistant", content: text)) }
                        activeHistory.append(ChatTurn(role: "user", content: toolBytes > 0
                            ? "[The output limit cut off your tool call before it was complete, so it did not run. Send it again in smaller parts.]"
                            : "[The output limit cut off your answer. Continue exactly where it stopped.]"))
                        activeHistory = Self.sanitizeChatTurns(activeHistory)
                        continue
                    }
                    if toolCalls.isEmpty, (finishedText + text).isEmpty { throw ProviderClientError.outputLimit }
                }

                for call in toolCalls {
                    await channel.send(
                        .toolCalls(
                            action: .toolCall(
                                id: call.id,
                                name: call.name,
                                action: .appendArguments(call.arguments, tokenCount: max(1, call.arguments.count / 4))
                            )
                        )
                    )
                }

                if let u = latestUsage {
                    let inputUsage = LanguageModelExecutorGenerationChannel.Usage.Input(
                        totalTokenCount: u.input,
                        cachedTokenCount: u.cachedInput
                    )
                    let outputUsage = LanguageModelExecutorGenerationChannel.Usage.Output(
                        totalTokenCount: u.output,
                        reasoningTokenCount: u.reasoning
                    )
                    // Tool calls come last in a step; a response event after them would open a new entry
                    // between the calls and their results.
                    if !toolCalls.isEmpty {
                        await channel.send(.toolCalls(action: .updateUsage(input: inputUsage, output: outputUsage)))
                    } else if !(finishedText + text).isEmpty {
                        await channel.send(
                            .response(entryID: responseEntryID, action: .updateUsage(input: inputUsage, output: outputUsage))
                        )
                    } else if emittedReasoning {
                        await channel.send(
                            .reasoning(
                                entryID: Self.reasoningEntryID(currentCallID),
                                action: .updateUsage(input: inputUsage, output: outputUsage)
                            )
                        )
                    }
                }
                return
            } catch let ProviderClientError.httpError(code, detail) where !Self.isTransientHTTPStatus(code) && !receivedAnything {
                if code == 401, isChatGPTPlan, !didRetry401 {
                    didRetry401 = true
                    if let refreshed = await ChatGPTAuthService.shared.ensureFreshAccessToken(
                        forProviderAccount: config.keychainAccount,
                        forceRefresh: true
                    ), !refreshed.isEmpty {
                        apiKey = refreshed
                        continue
                    }
                }
                guard code == 400 || code == 413 else { throw ProviderClientError.httpError(code, detail) }
                // Give up as little context as possible, one step at a time.
                let lower = detail.lowercased()
                let isTooLong = code == 413 || Self.contextOverflowPhrases.contains { lower.contains($0) }
                if isTooLong, !didRetrySmaller {
                    didRetrySmaller = true
                    activeHistory = Self.sanitizeChatTurns(
                        Self.compactTurnsUnderPressure(activeHistory, softTokenCeiling: max(4_000, stats.estimatedTokens / 2)).turns
                    )
                    continue
                }
                let mentionsReasoning = ["reasoning", "thinking", "signature", "encrypted", "summary", "effort", "budget_tokens"]
                    .contains { lower.contains($0) }
                if mentionsReasoning, !didRetryWithoutReplay, sendable.contains(where: { $0.replay != nil }) {
                    didRetryWithoutReplay = true
                    for i in activeHistory.indices { activeHistory[i].replay = nil }
                    continue
                }
                if mentionsReasoning, !didRetryWithoutReasoning, activeReasoningEffort != nil {
                    didRetryWithoutReasoning = true
                    activeReasoningEffort = nil
                    continue
                }
                let hadRichArtifacts = activeHistory.contains { !$0.toolCalls.isEmpty || $0.role == "tool" || !$0.images.isEmpty }
                let flattened = Self.flattenToCleanTextHistory(activeHistory)
                if !didRetry400Clean && hadRichArtifacts && !flattened.isEmpty {
                    didRetry400Clean = true
                    activeHistory = flattened
                    continue
                }
                throw ProviderClientError.httpError(code, detail)
            } catch {
                // Nothing from a dropped answer has run yet, so it is always safe to ask again.
                let isNetworkDrop = (error as? URLError).map(Self.isTransientURLError) ?? false
                var isBusy = false
                if case ProviderClientError.httpError(let code, _) = error { isBusy = Self.isTransientHTTPStatus(code) }
                guard !Task.isCancelled,
                      (isNetworkDrop && transientAttempt < 8) || (isBusy && transientAttempt < 5) else { throw error }
                transientAttempt += 1
                if emittedReasoning {
                    await channel.send(
                        .reasoning(entryID: Self.reasoningEntryID(currentCallID), action: .updateSignature(Data(), tokenCount: 0))
                    )
                }
                if !text.isEmpty {
                    await channel.send(
                        .response(entryID: responseEntryID, action: .replaceTextSegment(finishedText, tokenCount: 0))
                    )
                }
                let retryAfter = isBusy ? ProviderRetryHintStore.shared.consumeRetryAfter() : nil
                let delay = Self.transientBackoffSeconds(attempt: transientAttempt, retryAfter: retryAfter)
                ExecutionTraceBus.shared.emit(
                    .toolProgress(
                        toolName: "",
                        target: "",
                        statusLine: isNetworkDrop ? "Connection lost. Reconnecting…" : "\(config.providerName) is busy. Retrying…"
                    )
                )
                try await Task.sleep(for: .seconds(delay))
            }
        }
    }

    private static let contextOverflowPhrases = [
        "too long", "context length", "context_length", "context window", "maximum context", "too many tokens", "token limit",
    ]

    private static func reasoningEntryID(_ callID: UUID) -> String {
        "\(ExecutionTrace.provisionalReasoningPrefix)\(callID.uuidString)"
    }

    /// Sorted keys, because a transcript loaded from disk returns them in another order. The same bytes
    /// every time keep the prompt cache and the sealed reasoning valid.
    static func canonicalJSON(_ text: String) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else { return text }
        return String(decoding: data, as: UTF8.self)
    }

    private static func isJSONObject(_ text: String) -> Bool {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) is [String: Any]
    }

    static func isTransientHTTPStatus(_ code: Int) -> Bool {
        code == 429 || code == 500 || code == 502 || code == 503 || code == 529
    }

    static func isTransientURLError(_ error: URLError) -> Bool {
        switch error.code {
        case .networkConnectionLost, .timedOut, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet:
            return true
        default:
            return false
        }
    }

    static func transientBackoffSeconds(attempt: Int, retryAfter: Double?) -> Double {
        if let retryAfter, retryAfter.isFinite, retryAfter > 0 {
            return min(30.0, max(0.25, retryAfter))
        }
        let base = pow(2.0, Double(max(0, attempt - 1))) * 0.75
        let jitter = Double.random(in: 0.0...0.35)
        return min(12.0, base + jitter)
    }

    struct CompactionStats: Sendable {
        let estimatedTokens: Int
        let maskedOutputs: Int
        let compactedTurns: Int
    }

    /// Returns a provider-, endpoint-, and model-aware soft token ceiling for Tier-2 deterministic
    /// compaction so local servers (Ollama/LM Studio/MLX) never hit KV-cache OOM while large cloud
    /// models keep long coding contexts intact.
    static func softTokenCeiling(for kind: ProviderKind, baseURL: String = "", modelID: String) -> Int {
        let lowerModel = modelID.lowercased()
        let lowerURL = baseURL.lowercased()
        let isLocal = lowerURL.contains("localhost") || lowerURL.contains("127.0.0.1") || lowerURL.contains("::1")
        switch kind {
        case .appleOnDevice:
            return 6_000
        case .applePrivateCloud:
            return 24_000
        case .coreAI:
            if lowerModel.contains("128k") || lowerModel.contains("200k") { return 64_000 }
            return 24_000
        case .googleGemini:
            return 180_000
        case .anthropic:
            // Claude 5 models read up to 1M tokens, and re-reading a cached history costs little.
            if let version = ProviderClient.claudeVersion(of: modelID), version.major >= 5 { return 400_000 }
            return 140_000
        case .openAI:
            if lowerModel.contains("8k") { return 6_000 }
            if lowerModel.contains("16k") { return 12_000 }
            if lowerModel.contains("32k") { return 24_000 }
            return 110_000
        case .custom:
            if isLocal {
                if lowerModel.contains("128k") || lowerModel.contains("200k") { return 64_000 }
                return 24_000
            }
            if lowerModel.contains("8k") { return 6_000 }
            if lowerModel.contains("16k") { return 12_000 }
            if lowerModel.contains("32k") { return 24_000 }
            return 110_000
        }
    }

    private static func extractChatTurnsWithStats(
        from transcript: Transcript,
        kind: ProviderKind,
        baseURL: String,
        modelID: String
    ) -> ([ChatTurn], CompactionStats) {
        // Tier-1 KV-Cache-Safe Batched Observation Masking (JetBrains Research / SWE-agent):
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
        // Rewriting old outputs costs the prompt cache and the model's sealed reasoning, so it waits
        // until the history has used half of its budget.
        let ceiling = softTokenCeiling(for: kind, baseURL: baseURL, modelID: modelID)
        let needsMasking = estimateTokens(for: entries) > ceiling / 2
        let quantizedCompactCount = needsMasking ? (rawCompactCount / batchQuantum) * batchQuantum : 0
        let fullOutputCutoffIndex: Int = quantizedCompactCount > 0
            ? toolOutputIndices[quantizedCompactCount]
            : 0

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
        var maskedCount = 0
        // Reasoning belongs to the assistant turn that follows it.
        var pendingReasoning = ""
        var pendingReplay: ReasoningReplay?
        func attachReasoning(to index: Int?) {
            defer { pendingReasoning = ""; pendingReplay = nil }
            guard let index, turns.indices.contains(index), turns[index].role == "assistant" else { return }
            turns[index].reasoningText += pendingReasoning
            if let pendingReplay { turns[index].replay = pendingReplay }
        }
        for (idx, entry) in entries.enumerated() {
            switch entry {
            case .prompt(let prompt):
                attachReasoning(to: turns.indices.last)
                let (text, images) = extractContent(from: prompt.segments)
                if !text.isEmpty || !images.isEmpty {
                    turns.append(ChatTurn(role: "user", content: text, images: images))
                }
            case .response(let response):
                let (text, images) = extractContent(from: response.segments)
                if !text.isEmpty || !images.isEmpty {
                    turns.append(ChatTurn(role: "assistant", content: text, images: images))
                    attachReasoning(to: turns.indices.last)
                }
            case .toolCalls(let calls):
                let mapped: [ChatToolCall] = calls.map { call in
                    ChatToolCall(
                        id: call.id,
                        name: call.toolName,
                        argumentsJSON: canonicalJSON(call.arguments.jsonString)
                    )
                }
                if !mapped.isEmpty {
                    turns.append(ChatTurn(role: "assistant", content: "", toolCalls: mapped))
                    attachReasoning(to: turns.indices.last)
                }
            case .toolOutput(let output):
                let (rawText, _) = extractContent(from: output.segments)
                let content: String
                if idx < fullOutputCutoffIndex,
                   output.toolName == "read_file",
                   let pathKey = extractReadFilePathKey(from: rawText),
                   let latestIdx = latestReadIndexByPath[pathKey],
                   idx < latestIdx {
                    maskedCount += 1
                    content = "[Superseded earlier read of \(pathKey) — latest contents appear below]"
                } else if idx < fullOutputCutoffIndex && rawText.count > 1_200 {
                    maskedCount += 1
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
            case .reasoning(let reasoning):
                if let signature = reasoning.signature {
                    // An empty signature marks reasoning from an attempt that was dropped and retried.
                    guard !signature.isEmpty else { continue }
                    pendingReplay = try? JSONDecoder().decode(ReasoningReplay.self, from: signature)
                }
                pendingReasoning += extractContent(from: reasoning.segments).0
            case .instructions, .data:
                continue
            @unknown default:
                continue
            }
        }
        attachReasoning(to: turns.indices.last)

        // Tier-2 Deterministic Adaptive Marathon-Session Compaction (0 system prompt, 0 extra LLM call)
        let (finalTurns, compactedCount, estTokens) = compactTurnsUnderPressure(turns, softTokenCeiling: ceiling)
        return (finalTurns, CompactionStats(estimatedTokens: estTokens, maskedOutputs: maskedCount, compactedTurns: compactedCount))
    }

    /// Deterministically compacts middle turns when a marathon session exceeds `softTokenCeiling`
    /// while preserving Turn 1's original goal, follow-up user constraints, assistant decisions,
    /// exact touched file paths, recent commands, and the latest verbatim tail without splitting
    /// assistant tool-call / tool-result pairs. Quantizes compaction boundaries to preserve KV-cache hits.
    static func compactTurnsUnderPressure(
        _ turns: [ChatTurn],
        softTokenCeiling: Int = 110_000,
        keepRecentTail: Int = 4
    ) -> (turns: [ChatTurn], compactedCount: Int, estimatedTokens: Int) {
        let initialTokens = estimateTokens(for: turns)
        guard initialTokens > softTokenCeiling, turns.count > keepRecentTail + 2 else {
            return (turns, 0, initialTokens)
        }

        // Walk the history the way it grew. Each time it passes the ceiling, move the cut so that half the
        // ceiling stays verbatim. The cut then holds still until the next overflow, which keeps the prompt
        // cache warm, and it can fall inside one long turn between two tool steps.
        let sizes = turns.map { estimateTokens(for: [$0]) }
        let summaryAllowance = 900
        var tailStart = 1
        var running = sizes[0]
        for i in turns.indices.dropFirst() {
            running += sizes[i]
            guard running > softTokenCeiling else { continue }
            var kept = 0
            var cut = i + 1
            while cut - 1 > tailStart {
                let next = kept + sizes[cut - 1]
                if next > softTokenCeiling / 2, i + 1 - cut >= keepRecentTail { break }
                cut -= 1
                kept = next
            }
            if cut > i { continue }
            while cut > tailStart, turns[cut].role == "tool" {
                cut -= 1
                kept += sizes[cut]
            }
            if cut > tailStart {
                tailStart = cut
                running = sizes[0] + summaryAllowance + kept
            }
        }
        guard tailStart > 2 else {
            return (turns, 0, initialTokens)
        }

        let headTurn = turns[0]
        let middleSlice = turns[1..<tailStart]
        let tailSlice = turns[tailStart...]
        // The request being worked on stays word for word, even when its first steps are condensed.
        let currentRequest = middleSlice.last(where: { $0.role == "user" }).flatMap { request in
            tailSlice.contains { $0.role == "user" } ? nil : request
        }

        var userNotes: [String] = []
        var assistantNotes: [String] = []
        var touchedFiles: [String] = []
        var seenFiles = Set<String>()
        var recentCommands: [String] = []
        var editedFiles: [String] = []

        for t in middleSlice {
            let cleanText = t.content
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if t.role == "user" && !cleanText.isEmpty && !cleanText.hasPrefix("<workspace_context>") {
                let clipped = cleanText.count > 120 ? String(cleanText.prefix(117)) + "…" : cleanText
                userNotes.append(clipped)
            } else if t.role == "assistant" && t.toolCalls.isEmpty && !cleanText.isEmpty && !cleanText.hasPrefix("[Prior turn actions") {
                let firstSentence = cleanText.split(separator: ".", maxSplits: 1).first.map(String.init) ?? cleanText
                let clipped = firstSentence.count > 140 ? String(firstSentence.prefix(137)) + "…" : firstSentence
                assistantNotes.append(clipped)
            }
            for call in t.toolCalls {
                if let data = call.argumentsJSON.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if let p = obj["path"] as? String, !p.isEmpty, seenFiles.insert(p).inserted {
                        touchedFiles.append(p)
                    }
                    if let p = obj["path"] as? String, call.name.contains("edit") || call.name.contains("write"), !editedFiles.contains(p) {
                        editedFiles.append(p)
                    }
                    if let cmd = obj["command"] as? String, !cmd.isEmpty {
                        recentCommands.append(String(cmd.prefix(64)))
                    }
                }
            }
        }

        var summaryLines: [String] = [
            "[Rolling Context Compaction: \(middleSlice.count) earlier turns condensed to preserve context headroom]"
        ]
        if !userNotes.isEmpty {
            summaryLines.append("Earlier user instructions: " + userNotes.suffix(5).joined(separator: " | "))
        }
        if !assistantNotes.isEmpty {
            summaryLines.append("Earlier findings/decisions: " + assistantNotes.suffix(4).joined(separator: " | "))
        }
        if !touchedFiles.isEmpty {
            summaryLines.append("Touched/inspected files: \(touchedFiles.prefix(20).joined(separator: ", "))")
        }
        if !editedFiles.isEmpty {
            summaryLines.append("Files you already edited: \(editedFiles.suffix(20).joined(separator: ", "))")
        }
        if !recentCommands.isEmpty {
            summaryLines.append("Recent shell commands: \(recentCommands.suffix(6).joined(separator: " ; "))")
        }

        var summaryBody = summaryLines.joined(separator: "\n")
        if summaryBody.count > 3_200 {
            summaryBody = String(summaryBody.prefix(3_196)) + "…]"
        }
        let summaryTurn = ChatTurn(role: "assistant", content: summaryBody)
        var result: [ChatTurn] = [headTurn, summaryTurn]
        if let currentRequest { result.append(currentRequest) }
        result.append(contentsOf: tailSlice)
        return (result, middleSlice.count, estimateTokens(for: result))
    }

    /// Same estimate straight from the transcript, without re-encoding attached images.
    private static func estimateTokens(for entries: [Transcript.Entry]) -> Int {
        func length(_ segments: [Transcript.Segment]) -> Int {
            segments.reduce(0) { sum, segment in
                if case .text(let text) = segment { return sum + text.content.utf8.count }
                return sum
            }
        }
        var chars = 0
        for entry in entries {
            switch entry {
            case .prompt(let prompt): chars += length(prompt.segments)
            case .response(let response): chars += length(response.segments)
            case .toolOutput(let output): chars += length(output.segments)
            case .toolCalls(let calls): for call in calls { chars += call.arguments.jsonString.utf8.count }
            default: break
            }
        }
        return chars / 4
    }

    private static func estimateTokens(for turns: [ChatTurn]) -> Int {
        var chars = 0
        for t in turns {
            chars += t.content.count + 16
            for call in t.toolCalls {
                chars += call.name.count + call.argumentsJSON.count + 16
            }
        }
        return max(1, chars / 4)
    }

    /// Canonical cross-provider chat-history state machine.
    /// Guarantees every request sent to OpenAI Responses (`ChatGPT Plan`), OpenAI Chat Completions
    /// (`OpenRouter`, `Kilo Gateway`), Anthropic, and Gemini satisfies strict protocol invariants:
    /// 1. 1-to-1 paired `tool_calls` <-> `tool` outputs (drops dangling calls or orphaned outputs).
    /// 2. Provider-safe `call_id`s (`call_<n>_<alnum>`, <= 48 chars) and valid JSON object arguments.
    /// 3. Zero empty/whitespace-only turns and zero images attached to `assistant` turns.
    /// 4. Valid leading `user` role and merged consecutive same-role plain turns.
    static func sanitizeChatTurns(_ rawTurns: [ChatTurn]) -> [ChatTurn] {
        var paired: [ChatTurn] = []
        var callSeq = 0
        var i = 0

        while i < rawTurns.count {
            let turn = rawTurns[i]

            if turn.role == "tool" {
                // Orphaned tool output without a preceding assistant tool_calls turn -> drop.
                i += 1
                continue
            }

            if turn.role == "assistant" && !turn.toolCalls.isEmpty {
                // Collect matching `tool` turns even if a stray plain-text assistant entry
                // appeared between `.toolCalls` and `.toolOutput` in the transcript.
                var j = i + 1
                var outputsByRawID: [String: ChatTurn] = [:]
                var trailingAssistantParts: [String] = []
                let expectedIDs = Set(turn.toolCalls.map(\.id))

                while j < rawTurns.count {
                    let candidate = rawTurns[j]
                    if candidate.role == "tool" {
                        if let rawID = candidate.toolCallID, !rawID.isEmpty {
                            outputsByRawID[rawID] = candidate
                        }
                        j += 1
                    } else if candidate.role == "assistant", candidate.toolCalls.isEmpty {
                        // Only bridge across a plain assistant text turn if a matching tool output follows.
                        let hasMatchingToolAhead = rawTurns[(j + 1)...].prefix(while: { $0.role != "user" && $0.toolCalls.isEmpty }).contains {
                            $0.role == "tool" && ($0.toolCallID.map { expectedIDs.contains($0) } ?? false)
                        }
                        if hasMatchingToolAhead {
                            let t = candidate.content.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !t.isEmpty { trailingAssistantParts.append(candidate.content) }
                            j += 1
                        } else {
                            break
                        }
                    } else {
                        break
                    }
                }

                // Merge immediately preceding plain assistant prose into this tool-calling turn
                // so OpenAI-compatible / DeepSeek / Anthropic / Gemini endpoints receive a single
                // canonical `assistant` message with both `content` and `tool_calls`.
                var combinedContent = turn.content
                var reasoningText = turn.reasoningText
                var replay = turn.replay
                if let prev = paired.last, prev.role == "assistant", prev.toolCalls.isEmpty, prev.images.isEmpty {
                    paired.removeLast()
                    reasoningText = prev.reasoningText + reasoningText
                    replay = replay ?? prev.replay
                    combinedContent = combinedContent.isEmpty ? prev.content : prev.content + "\n\n" + combinedContent
                }
                if !trailingAssistantParts.isEmpty {
                    let extra = trailingAssistantParts.joined(separator: "\n\n")
                    combinedContent = combinedContent.isEmpty ? extra : combinedContent + extra
                }

                var validCalls: [ChatToolCall] = []
                var validOutputs: [ChatTurn] = []
                var seenRawIDs = Set<String>()

                for call in turn.toolCalls {
                    guard !call.name.isEmpty,
                          seenRawIDs.insert(call.id).inserted,
                          let matchedOut = outputsByRawID[call.id] else {
                        continue
                    }
                    callSeq += 1
                    let safeID = makeProviderSafeCallID(rawID: call.id, sequence: callSeq)
                    GeminiThoughtSignatureStore.shared.alias(from: call.id, to: safeID)
                    let safeArgs = normalizeJSONObjectString(call.argumentsJSON)
                    validCalls.append(ChatToolCall(id: safeID, name: call.name, argumentsJSON: safeArgs))
                    let outContent = matchedOut.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? "(empty output)"
                        : matchedOut.content
                    validOutputs.append(
                        ChatTurn(
                            role: "tool",
                            content: outContent,
                            toolCallID: safeID,
                            toolName: call.name
                        )
                    )
                }

                if !validCalls.isEmpty {
                    var caller = ChatTurn(role: "assistant", content: combinedContent, toolCalls: validCalls)
                    caller.reasoningText = reasoningText
                    caller.replay = replay
                    paired.append(caller)
                    paired.append(contentsOf: validOutputs)
                } else {
                    let trimmed = combinedContent.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        paired.append(ChatTurn(role: "assistant", content: combinedContent))
                    }
                }
                i = j
                continue
            }

            if turn.role == "assistant" {
                // Never attach images to assistant turns (rejected with HTTP 400 on Responses API).
                let trimmed = turn.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    var answer = ChatTurn(role: "assistant", content: turn.content)
                    answer.reasoningText = turn.reasoningText
                    answer.replay = turn.replay
                    paired.append(answer)
                }
                i += 1
                continue
            }

            // User turn
            let trimmed = turn.content.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty || !turn.images.isEmpty {
                paired.append(ChatTurn(role: "user", content: turn.content, images: turn.images))
            }
            i += 1
        }

        // Drop leading non-user turns (e.g. stale assistant fragment after compaction or reload).
        while let first = paired.first, first.role != "user" {
            paired.removeFirst()
        }

        // Merge consecutive plain same-role turns so strict providers (Anthropic/Gemini/OpenRouter)
        // never reject alternating-role violations with HTTP 400.
        var normalized: [ChatTurn] = []
        for turn in paired {
            if let last = normalized.last,
               last.role == turn.role,
               last.role != "tool",
               last.toolCalls.isEmpty,
               turn.toolCalls.isEmpty {
                let mergedText: String = {
                    if last.content.isEmpty { return turn.content }
                    if turn.content.isEmpty { return last.content }
                    return last.content + "\n\n" + turn.content
                }()
                var merged = ChatTurn(role: last.role, content: mergedText, images: last.images + turn.images)
                merged.reasoningText = last.reasoningText + turn.reasoningText
                merged.replay = turn.replay ?? last.replay
                normalized[normalized.count - 1] = merged
            } else {
                normalized.append(turn)
            }
        }
        return normalized
    }

    /// Fallback recovery for HTTP 400 caused by cross-provider tool/image history incompatibility:
    /// preserves all user/assistant dialogue cleanly as text-only alternating turns.
    static func flattenToCleanTextHistory(_ turns: [ChatTurn]) -> [ChatTurn] {
        let textOnly: [ChatTurn] = turns.compactMap { turn in
            guard turn.role == "user" || turn.role == "assistant" else { return nil }
            let trimmed = turn.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return ChatTurn(role: turn.role, content: turn.content)
        }
        return sanitizeChatTurns(textOnly)
    }

    private static func makeProviderSafeCallID(rawID: String, sequence: Int) -> String {
        // Already cleaned once: keep it, so repeated cleaning never changes the history.
        if rawID.hasPrefix("call_\(sequence)_"), rawID.count <= 48 { return rawID }
        let filtered = rawID.unicodeScalars.filter { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-"
        }
        let suffix = String(String.UnicodeScalarView(filtered).prefix(28))
        return suffix.isEmpty ? "call_\(sequence)" : "call_\(sequence)_\(suffix)"
    }

    private static func normalizeJSONObjectString(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              obj is [String: Any] else {
            return "{}"
        }
        return trimmed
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
