//
//  ProviderClient.swift
//  agent
//

import Foundation
import os

nonisolated struct ChatImagePayload: Sendable {
    let mimeType: String
    let base64: String
}

nonisolated struct ChatToolCall: Sendable {
    let id: String
    let name: String
    let argumentsJSON: String
}

nonisolated struct ProviderToolDefinition: @unchecked Sendable {
    let name: String
    let description: String
    let parametersJSON: [String: Any]
}

nonisolated enum ProviderToolCallingMode: Sendable, Equatable {
    case allowed
    case required
    case disallowed
}

nonisolated enum ProviderReasoningEffort: String, Sendable, Equatable {
    case low
    case medium
    case high
}

nonisolated enum ProviderStreamEvent: Sendable {
    case networkCallStarted(id: UUID, host: String, path: String)
    case networkConnected(NetworkCallMetrics)
    case networkMetricsCompleted(NetworkCallMetrics)
    case reasoning(String)
    case text(String)
    /// A finished sealed reasoning block as provider JSON, to be sent back with the next request.
    case reasoningBlock(String)
    case toolCall(id: String, name: String, argumentsDelta: String)
    /// The provider's output limit cut the answer short.
    case truncated
    case usage(input: Int, cachedInput: Int, output: Int, reasoning: Int)
}

nonisolated struct ChatTurn: Sendable {
    let role: String // "user", "assistant", or "tool"
    let content: String
    let images: [ChatImagePayload]
    let toolCalls: [ChatToolCall]
    let toolCallID: String?
    let toolName: String?
    /// Reasoning that led to this assistant turn, as plain text (DeepSeek requires it back).
    var reasoningText = ""
    /// The same reasoning in the provider's sealed form.
    var replay: ReasoningReplay?

    init(
        role: String,
        content: String,
        images: [ChatImagePayload] = [],
        toolCalls: [ChatToolCall] = [],
        toolCallID: String? = nil,
        toolName: String? = nil
    ) {
        self.role = role
        self.content = content
        self.images = images
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
        self.toolName = toolName
    }
}

nonisolated struct ProviderConnectionResult: Sendable {
    let isConnected: Bool
    let message: String
    let models: [String]
}

nonisolated enum ProviderClientError: LocalizedError {
    case invalidURL
    case missingAPIKey(String)
    case httpError(Int, String)
    case refused
    case outputLimit

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid provider Base URL."
        case .missingAPIKey(let name):
            return "Missing API key for \(name). Add it in Settings → Providers."
        case .httpError(let code, let detail):
            return "HTTP \(code): \(detail)"
        case .refused:
            return "Claude's safety system declined this request. Rephrase it or pick another model."
        case .outputLimit:
            return "The model reached its output limit before it could answer. Ask for a smaller step or pick another model."
        }
    }
}

// MARK: - Gemini 3/4 Thought-Signature Round-Trip Store & HTTP Retry-After Hint Store

/// Preserves opaque `thoughtSignature` tokens emitted alongside Gemini `functionCall` parts
/// across `ExternalLanguageModelExecutor.sanitizeChatTurns` call-ID remapping so multi-turn
/// Gemini 3/4 function calling never fails with HTTP 400.
nonisolated final class GeminiThoughtSignatureStore: Sendable {
    static let shared = GeminiThoughtSignatureStore()

    private struct State {
        var signatures: [String: String] = [:]
        var order: [String] = []
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private static let maxEntries = 512

    private init() {}

    func store(signature: String, for callID: String) {
        guard !signature.isEmpty, !callID.isEmpty else { return }
        lock.withLock { state in
            if state.signatures[callID] == nil {
                state.order.append(callID)
            }
            state.signatures[callID] = signature
            if state.order.count > Self.maxEntries {
                let overflow = state.order.count - Self.maxEntries
                for stale in state.order.prefix(overflow) {
                    state.signatures.removeValue(forKey: stale)
                }
                state.order.removeFirst(overflow)
            }
        }
    }

    func alias(from rawID: String, to safeID: String) {
        guard rawID != safeID, !rawID.isEmpty, !safeID.isEmpty else { return }
        lock.withLock { state in
            guard let sig = state.signatures[rawID] else { return }
            if state.signatures[safeID] == nil {
                state.order.append(safeID)
            }
            state.signatures[safeID] = sig
        }
    }

    func signature(for callID: String) -> String? {
        lock.withLock { $0.signatures[callID] }
    }
}

/// Stores the latest HTTP `Retry-After` delay (in seconds) returned by a rate-limited provider
/// so `ExternalLanguageModelExecutor` backs off cleanly before retrying.
nonisolated final class ProviderRetryHintStore: Sendable {
    static let shared = ProviderRetryHintStore()

    private let lock = OSAllocatedUnfairLock<Double?>(initialState: nil)

    private init() {}

    func recordRetryAfter(seconds: Double?) {
        guard let seconds, seconds.isFinite, seconds > 0 else { return }
        let clamped = min(30.0, max(0.25, seconds))
        lock.withLock { $0 = clamped }
    }

    func consumeRetryAfter() -> Double? {
        lock.withLock { val in
            let out = val
            val = nil
            return out
        }
    }
}

// MARK: - Official Apple URLSessionTaskDelegate for Real Millisecond Network Telemetry

private nonisolated final class ProviderTaskMetricsDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let callID: UUID
    private let host: String
    private let path: String
    private let startedAt: Date
    private let onMetrics: @Sendable (NetworkCallMetrics) -> Void

    init(
        callID: UUID,
        host: String,
        path: String,
        startedAt: Date,
        onMetrics: @escaping @Sendable (NetworkCallMetrics) -> Void
    ) {
        self.callID = callID
        self.host = host
        self.path = path
        self.startedAt = startedAt
        self.onMetrics = onMetrics
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        let tx = metrics.transactionMetrics.last
        let httpStatus = (tx?.response as? HTTPURLResponse)?.statusCode
            ?? (task.response as? HTTPURLResponse)?.statusCode

        func msBetween(_ start: Date?, _ end: Date?) -> Int? {
            guard let start, let end else { return nil }
            return max(0, Int((end.timeIntervalSince(start) * 1000).rounded()))
        }

        let collected = NetworkCallMetrics(
            id: callID,
            host: host,
            path: path,
            httpStatus: httpStatus,
            networkProtocol: tx?.networkProtocolName,
            dnsMs: msBetween(tx?.domainLookupStartDate, tx?.domainLookupEndDate),
            tcpMs: msBetween(tx?.connectStartDate, tx?.connectEndDate),
            tlsMs: msBetween(tx?.secureConnectionStartDate, tx?.secureConnectionEndDate),
            ttfbMs: msBetween(tx?.requestStartDate, tx?.responseStartDate),
            totalMs: max(0, Int((metrics.taskInterval.duration * 1000).rounded())),
            isOnDevice: false,
            startedAt: startedAt
        )
        onMetrics(collected)
    }
}

// MARK: - Lightweight <think>...</think> Inline Reasoning Splitter (DeepSeek / Qwen / Ollama)

private nonisolated struct InlineThinkTagParser {
    private static let openTag = "<think>"
    private static let closeTag = "</think>"

    private var insideThink = false
    private var buffer = ""

    /// Returns the length of the longest trailing suffix of `text` that is a proper prefix of `tag`.
    /// Only holds back partial `<think>` / `</think>` prefixes so normal prose streams immediately
    /// with zero held-back characters and zero mid-word splits before tool calls.
    private static func trailingTagPrefixLength(in text: String, tag: String) -> Int {
        guard !text.isEmpty else { return 0 }
        let maxLen = min(text.count, tag.count - 1)
        guard maxLen > 0 else { return 0 }
        for len in stride(from: maxLen, through: 1, by: -1) {
            if text.hasSuffix(tag.prefix(len)) {
                return len
            }
        }
        return 0
    }

    mutating func push(_ chunk: String) -> (reasoning: String, text: String) {
        buffer += chunk
        var reasoningOut = ""
        var textOut = ""

        while !buffer.isEmpty {
            if insideThink {
                if let closeRange = buffer.range(of: Self.closeTag) {
                    reasoningOut += buffer[..<closeRange.lowerBound]
                    buffer.removeSubrange(..<closeRange.upperBound)
                    insideThink = false
                } else {
                    let holdCount = Self.trailingTagPrefixLength(in: buffer, tag: Self.closeTag)
                    let safeCount = buffer.count - holdCount
                    if safeCount > 0 {
                        let splitIdx = buffer.index(buffer.startIndex, offsetBy: safeCount)
                        reasoningOut += buffer[..<splitIdx]
                        buffer.removeSubrange(..<splitIdx)
                    }
                    break
                }
            } else {
                if let openRange = buffer.range(of: Self.openTag) {
                    textOut += buffer[..<openRange.lowerBound]
                    buffer.removeSubrange(..<openRange.upperBound)
                    insideThink = true
                } else {
                    let holdCount = Self.trailingTagPrefixLength(in: buffer, tag: Self.openTag)
                    let safeCount = buffer.count - holdCount
                    if safeCount > 0 {
                        let splitIdx = buffer.index(buffer.startIndex, offsetBy: safeCount)
                        textOut += buffer[..<splitIdx]
                        buffer.removeSubrange(..<splitIdx)
                    }
                    break
                }
            }
        }
        return (reasoningOut, textOut)
    }

    mutating func flush() -> (reasoning: String, text: String) {
        let remaining = buffer
        buffer = ""
        return insideThink ? (remaining, "") : ("", remaining)
    }
}

/// Dedicated bounded ephemeral URLSession for short-lived non-streaming API calls
/// (model discovery, OAuth token exchange, web search/fetch, registry sync, MCP HTTP).
/// Avoids URLSession.shared's 60s request / 7-day resource timeouts and shared cache/cookie state.
nonisolated enum AgentHTTPClient {
    static let shortSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 45
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 8
        config.urlCache = nil
        config.httpCookieStorage = nil
        return URLSession(configuration: config)
    }()
}

nonisolated enum ProviderClient {
    private static let logger = Logger(subsystem: "akash.silicon", category: "ProviderClient")

    /// Dedicated pooled URLSession for long-running SSE reasoning streams (avoids URLSession.shared's
    /// 60s request timeout on slow thinking models while preserving HTTP/2 connection reuse).
    private static let streamingSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 180
        config.timeoutIntervalForResource = 3600
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: config)
    }()

    // MARK: - Live Connection Test & Model Discovery

    /// The part before the endpoint. Providers often document the full address (`…/v1/chat/completions`), so
    /// that is what gets pasted; adding the endpoint to it again only gives 404.
    static func cleanBaseURL(_ text: String) -> String {
        var base = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while true {
            while base.hasSuffix("/") { base.removeLast() }
            guard let endpoint = ["/chat/completions", "/messages", "/responses", "/models"].first(where: { base.lowercased().hasSuffix($0) }) else { return base }
            base.removeLast(endpoint.count)
        }
    }

    static func testAndFetchModels(
        kind: ProviderKind,
        baseURL: String,
        apiKey: String?
    ) async -> ProviderConnectionResult {
        let cleanBase = cleanBaseURL(baseURL)
        guard !cleanBase.isEmpty else {
            return ProviderConnectionResult(isConnected: false, message: "Enter a Base URL first.", models: [])
        }

        let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if kind.requiresAPIKey && trimmedKey.isEmpty {
            return ProviderConnectionResult(isConnected: false, message: "Enter an API key first.", models: [])
        }

        do {
            switch kind {
            case .anthropic:
                guard let url = URL(string: "\(cleanBase)/models") else { throw ProviderClientError.invalidURL }
                var req = URLRequest(url: url)
                req.httpMethod = "GET"
                req.setValue(trimmedKey, forHTTPHeaderField: "x-api-key")
                req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
                let (data, response) = try await AgentHTTPClient.shortSession.data(for: req)
                try validateHTTP(response: response, data: data)
                let ids = parseOpenAIOrAnthropicModels(from: data)
                return ProviderConnectionResult(
                    isConnected: true,
                    message: ids.isEmpty ? "Connected to Anthropic." : "Connected · \(ids.count) models found",
                    models: ids
                )

            case .googleGemini:
                guard var components = URLComponents(string: "\(cleanBase)/models") else {
                    throw ProviderClientError.invalidURL
                }
                components.queryItems = [URLQueryItem(name: "key", value: trimmedKey)]
                guard let url = components.url else { throw ProviderClientError.invalidURL }
                var req = URLRequest(url: url)
                req.httpMethod = "GET"
                let (data, response) = try await AgentHTTPClient.shortSession.data(for: req)
                try validateHTTP(response: response, data: data)
                let ids = parseGeminiModels(from: data)
                return ProviderConnectionResult(
                    isConnected: true,
                    message: ids.isEmpty ? "Connected to Gemini." : "Connected · \(ids.count) models found",
                    models: ids
                )

            case .openAI, .custom:
                guard let url = URL(string: "\(cleanBase)/models") else { throw ProviderClientError.invalidURL }
                var req = URLRequest(url: url)
                req.httpMethod = "GET"
                req.setValue("application/json", forHTTPHeaderField: "Accept")
                if !trimmedKey.isEmpty {
                    req.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
                }
                let (data, response) = try await AgentHTTPClient.shortSession.data(for: req)
                try validateHTTP(response: response, data: data)
                let ids = parseOpenAIOrAnthropicModels(from: data)
                return ProviderConnectionResult(
                    isConnected: true,
                    message: ids.isEmpty ? "Connected." : "Connected · \(ids.count) models found",
                    models: ids
                )

            case .appleOnDevice, .applePrivateCloud, .coreAI:
                return ProviderConnectionResult(isConnected: true, message: "Built-in Apple Intelligence", models: [])
            }
        } catch {
            return ProviderConnectionResult(isConnected: false, message: error.localizedDescription, models: [])
        }
    }

    // MARK: - Direct Streaming (Zero System Prompt, Vision + Native Tool Calling + Full Telemetry)

    static func stream(
        kind: ProviderKind,
        providerName: String,
        baseURL: String,
        modelID: String,
        apiKey: String?,
        history: [ChatTurn],
        tools: [ProviderToolDefinition] = [],
        toolCallingMode: ProviderToolCallingMode = .allowed,
        reasoningEffort: ProviderReasoningEffort? = nil
    ) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let cleanBase = cleanBaseURL(baseURL)
                    let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

                    if kind.requiresAPIKey && trimmedKey.isEmpty {
                        throw ProviderClientError.missingAPIKey(providerName)
                    }

                    switch kind {
                    case .anthropic:
                        try await streamAnthropic(
                            baseURL: cleanBase,
                            modelID: modelID,
                            apiKey: trimmedKey,
                            history: history,
                            tools: tools,
                            toolCallingMode: toolCallingMode,
                            reasoningEffort: reasoningEffort,
                            continuation: continuation
                        )
                    case .googleGemini:
                        try await streamGemini(
                            baseURL: cleanBase,
                            modelID: modelID,
                            apiKey: trimmedKey,
                            history: history,
                            tools: tools,
                            toolCallingMode: toolCallingMode,
                            reasoningEffort: reasoningEffort,
                            continuation: continuation
                        )
                    case .openAI where providerName == ChatGPTAuthService.chatGPTProviderName:
                        try await streamOpenAIResponses(
                            baseURL: cleanBase,
                            modelID: modelID,
                            apiKey: trimmedKey,
                            history: history,
                            tools: tools,
                            toolCallingMode: toolCallingMode,
                            reasoningEffort: reasoningEffort,
                            continuation: continuation
                        )
                    case .openAI, .custom:
                        try await streamOpenAICompatible(
                            baseURL: cleanBase,
                            modelID: modelID,
                            apiKey: trimmedKey,
                            history: history,
                            tools: tools,
                            toolCallingMode: toolCallingMode,
                            reasoningEffort: reasoningEffort,
                            continuation: continuation
                        )
                    case .appleOnDevice, .applePrivateCloud, .coreAI:
                        break
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    // MARK: - Anthropic SSE (Text + Thinking + Vision + Native Tool Use + Usage)

    private static func streamAnthropic(
        baseURL: String,
        modelID: String,
        apiKey: String,
        history: [ChatTurn],
        tools: [ProviderToolDefinition],
        toolCallingMode: ProviderToolCallingMode,
        reasoningEffort: ProviderReasoningEffort?,
        continuation: AsyncThrowingStream<ProviderStreamEvent, Error>.Continuation
    ) async throws {
        guard let url = URL(string: "\(baseURL)/messages") else { throw ProviderClientError.invalidURL }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

        var messagesPayload: [[String: Any]] = []
        for turn in history {
            if turn.role == "tool" {
                let resultBlock: [String: Any] = [
                    "type": "tool_result",
                    "tool_use_id": turn.toolCallID ?? UUID().uuidString,
                    "content": turn.content.isEmpty ? "(empty output)" : turn.content,
                ]
                // Merge consecutive parallel tool_result turns into a single `user` message
                // (Anthropic strictly rejects consecutive `user` messages with HTTP 400).
                if var last = messagesPayload.last,
                   (last["role"] as? String) == "user",
                   var blocks = last["content"] as? [[String: Any]],
                   (blocks.last?["type"] as? String) == "tool_result" {
                    blocks.append(resultBlock)
                    last["content"] = blocks
                    messagesPayload[messagesPayload.count - 1] = last
                } else {
                    messagesPayload.append([
                        "role": "user",
                        "content": [resultBlock],
                    ])
                }
                continue
            }
            if !turn.toolCalls.isEmpty {
                var blocks = Self.replayObjects(turn)
                if !turn.content.isEmpty {
                    blocks.append(["type": "text", "text": turn.content])
                }
                for call in turn.toolCalls {
                    let inputObj = (try? JSONSerialization.jsonObject(
                        with: Data(call.argumentsJSON.utf8)
                    ) as? [String: Any]) ?? [:]
                    blocks.append([
                        "type": "tool_use",
                        "id": call.id,
                        "name": call.name,
                        "input": inputObj,
                    ])
                }
                messagesPayload.append(["role": "assistant", "content": blocks])
                continue
            }
            if turn.images.isEmpty {
                let reasoning = Self.replayObjects(turn)
                messagesPayload.append([
                    "role": turn.role,
                    "content": reasoning.isEmpty
                        ? turn.content as Any
                        : reasoning + [["type": "text", "text": turn.content]],
                ])
                continue
            }
            var blocks: [[String: Any]] = turn.images.map { img in
                [
                    "type": "image",
                    "source": [
                        "type": "base64",
                        "media_type": img.mimeType,
                        "data": img.base64,
                    ],
                ]
            }
            if !turn.content.isEmpty {
                blocks.append(["type": "text", "text": turn.content])
            }
            messagesPayload.append(["role": turn.role, "content": blocks])
        }

        // Prompt caching: mark the newest message, and the previous request's newest message so a step
        // with many parallel tool results still finds the cached prefix.
        let userIndices = messagesPayload.indices.filter { messagesPayload[$0]["role"] as? String == "user" }
        for index in userIndices.suffix(2) {
            var blocks = (messagesPayload[index]["content"] as? [[String: Any]])
                ?? [["type": "text", "text": messagesPayload[index]["content"] as? String ?? ""]]
            guard !blocks.isEmpty else { continue }
            blocks[blocks.count - 1]["cache_control"] = ["type": "ephemeral"]
            messagesPayload[index]["content"] = blocks
        }

        let thinkingMode = Self.claudeThinking(modelID: modelID)
        let maxTokens = Self.anthropicMaxTokens(for: modelID)
        var body: [String: Any] = [
            "model": modelID,
            "max_tokens": maxTokens,
            "stream": true,
            "messages": messagesPayload,
        ]
        if let effort = reasoningEffort {
            switch thinkingMode {
            case .adaptive:
                body["thinking"] = ["type": "adaptive", "display": "summarized"]
                // Medium means "no preference" here: leave each model on its own default.
                if effort != .medium { body["output_config"] = ["effort": effort.rawValue] }
            case .budget where Self.canThink(after: history):
                let budget = switch effort {
                case .low: 2048
                case .medium: 4096
                case .high: 8192
                }
                body["thinking"] = ["type": "enabled", "budget_tokens": budget]
            case .budget, .none:
                break
            }
        }
        if !tools.isEmpty && toolCallingMode != .disallowed {
            let sortedTools = tools.sorted { $0.name < $1.name }
            var mappedTools: [[String: Any]] = sortedTools.map { tool in
                [
                    "name": tool.name,
                    "description": tool.description,
                    "input_schema": tool.parametersJSON,
                ] as [String: Any]
            }
            // Cache the entire tool schema block once across all turns of the coding session
            if let lastToolIdx = mappedTools.indices.last {
                mappedTools[lastToolIdx]["cache_control"] = ["type": "ephemeral"]
            }
            body["tools"] = mappedTools
            body["tool_choice"] = [
                // Models with adaptive thinking reject a forced tool choice.
                "type": toolCallingMode == .required && thinkingMode != .adaptive ? "any" : "auto"
            ]
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])

        let callID = UUID()
        let host = url.host ?? baseURL
        let path = url.path
        let startedAt = Date()
        continuation.yield(.networkCallStarted(id: callID, host: host, path: path))

        let metricsDelegate = ProviderTaskMetricsDelegate(
            callID: callID,
            host: host,
            path: path,
            startedAt: startedAt
        ) { metrics in
            continuation.yield(.networkMetricsCompleted(metrics))
        }

        let (bytes, response) = try await streamingSession.bytes(for: req, delegate: metricsDelegate)
        let ttfbMs = max(0, Int((Date().timeIntervalSince(startedAt) * 1000).rounded()))
        let httpStatus = (response as? HTTPURLResponse)?.statusCode
        continuation.yield(
            .networkConnected(
                NetworkCallMetrics(
                    id: callID,
                    host: host,
                    path: path,
                    httpStatus: httpStatus,
                    ttfbMs: ttfbMs,
                    isOnDevice: false,
                    startedAt: startedAt
                )
            )
        )
        try await validateStreamHTTP(response: response, bytes: bytes)

        var activeToolByBlockIndex: [Int: (id: String, name: String)] = [:]
        var emittedArgsForBlockIndex = Set<Int>()
        var inputTokens = 0
        var cachedInputTokens = 0
        var outputTokens = 0
        var reasoningChars = 0
        var openThinking: [Int: (type: String, text: String, signature: String)] = [:]
        var reachedEnd = false

        let decoder = JSONDecoder()
        for try await line in bytes.lines {
            if Task.isCancelled { break }
            guard line.hasPrefix("data:") else { continue }
            let jsonStr = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            guard let data = jsonStr.data(using: .utf8),
                  let event = try? decoder.decode(AnthropicSSEEventDTO.self, from: data) else { continue }

            switch event.type {
            case "message_start":
                if let usage = event.message?.usage {
                    inputTokens = usage.input_tokens ?? inputTokens
                    cachedInputTokens = usage.cache_read_input_tokens ?? cachedInputTokens
                    continuation.yield(.usage(input: inputTokens, cachedInput: cachedInputTokens, output: outputTokens, reasoning: reasoningChars / 4))
                }
            case "message_delta":
                switch event.delta?.stop_reason {
                case "max_tokens", "model_context_window_exceeded":
                    continuation.yield(.truncated)
                case "refusal":
                    throw ProviderClientError.refused
                default:
                    break
                }
                if let usage = event.usage {
                    outputTokens = usage.output_tokens ?? outputTokens
                    continuation.yield(.usage(input: inputTokens, cachedInput: cachedInputTokens, output: outputTokens, reasoning: reasoningChars / 4))
                }
            case "content_block_start":
                if let index = event.index, let block = event.content_block {
                    if block.type == "thinking" {
                        openThinking[index] = ("thinking", block.thinking ?? "", block.signature ?? "")
                    } else if block.type == "redacted_thinking" {
                        openThinking[index] = ("redacted_thinking", "", block.data ?? "")
                    }
                }
                if let index = event.index,
                   let block = event.content_block,
                   block.type == "tool_use",
                   let id = block.id,
                   let name = block.name {
                    activeToolByBlockIndex[index] = (id, name)
                }
            case "content_block_delta":
                guard let delta = event.delta else { continue }
                if delta.type == "signature_delta", let index = event.index {
                    openThinking[index]?.signature += delta.signature ?? ""
                } else if delta.type == "thinking_delta", let thinking = delta.thinking, !thinking.isEmpty {
                    if let index = event.index { openThinking[index]?.text += thinking }
                    reasoningChars += thinking.count
                    continuation.yield(.reasoning(thinking))
                } else if let text = delta.text {
                    continuation.yield(.text(text))
                } else if delta.type == "input_json_delta",
                          let partialJSON = delta.partial_json,
                          let index = event.index,
                          let active = activeToolByBlockIndex[index],
                          !partialJSON.isEmpty {
                    emittedArgsForBlockIndex.insert(index)
                    continuation.yield(.toolCall(id: active.id, name: active.name, argumentsDelta: partialJSON))
                }
            case "content_block_stop":
                if let index = event.index, let block = openThinking.removeValue(forKey: index), !block.signature.isEmpty {
                    let json = block.type == "thinking"
                        ? ["type": "thinking", "thinking": block.text, "signature": block.signature]
                        : ["type": "redacted_thinking", "data": block.signature]
                    Self.yieldReasoningBlock(json, to: continuation)
                }
                if let index = event.index,
                   let active = activeToolByBlockIndex.removeValue(forKey: index),
                   !emittedArgsForBlockIndex.contains(index) {
                    continuation.yield(.toolCall(id: active.id, name: active.name, argumentsDelta: "{}"))
                }
            case "message_stop":
                reachedEnd = true
            case "error":
                // Overload and server errors can arrive inside a stream that started with HTTP 200.
                let code = switch event.error?.type {
                case "overloaded_error": 529
                case "rate_limit_error": 429
                case "invalid_request_error": 400
                default: 500
                }
                throw ProviderClientError.httpError(code, event.error?.message ?? "Claude stopped the stream.")
            default:
                break
            }
            if reachedEnd { break }
        }
        try Task.checkCancellation()
        // A connection that closes early is a dropped answer, not a finished one.
        if !reachedEnd { throw URLError(.networkConnectionLost) }
    }

    // MARK: - Google Gemini SSE (Text + Thoughts + Vision + Native Function Calling + Usage)

    private static func streamGemini(
        baseURL: String,
        modelID: String,
        apiKey: String,
        history: [ChatTurn],
        tools: [ProviderToolDefinition],
        toolCallingMode: ProviderToolCallingMode,
        reasoningEffort: ProviderReasoningEffort?,
        continuation: AsyncThrowingStream<ProviderStreamEvent, Error>.Continuation
    ) async throws {
        let normalizedModel = modelID.hasPrefix("models/") ? String(modelID.dropFirst(7)) : modelID
        guard var components = URLComponents(string: "\(baseURL)/models/\(normalizedModel):streamGenerateContent") else {
            throw ProviderClientError.invalidURL
        }
        components.queryItems = [
            URLQueryItem(name: "alt", value: "sse"),
            URLQueryItem(name: "key", value: apiKey),
        ]
        guard let url = components.url else { throw ProviderClientError.invalidURL }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

        var contents: [[String: Any]] = []
        for turn in history {
            if turn.role == "tool" {
                let responsePart: [String: Any] = [
                    "functionResponse": [
                        "name": turn.toolName ?? "tool",
                        "response": ["result": turn.content.isEmpty ? "(empty output)" : turn.content],
                    ]
                ]
                // Merge consecutive parallel functionResponse turns into a single `user` turn.
                if var last = contents.last,
                   (last["role"] as? String) == "user",
                   var parts = last["parts"] as? [[String: Any]],
                   parts.last?["functionResponse"] != nil {
                    parts.append(responsePart)
                    last["parts"] = parts
                    contents[contents.count - 1] = last
                } else {
                    contents.append([
                        "role": "user",
                        "parts": [responsePart],
                    ])
                }
                continue
            }
            if !turn.toolCalls.isEmpty {
                let text: [[String: Any]] = turn.content.isEmpty ? [] : [["text": turn.content]]
                let parts: [[String: Any]] = text + turn.toolCalls.map { call in
                    let argsObj = (try? JSONSerialization.jsonObject(
                        with: Data(call.argumentsJSON.utf8)
                    ) as? [String: Any]) ?? [:]
                    var part: [String: Any] = [
                        "functionCall": [
                            "name": call.name,
                            "args": argsObj,
                        ]
                    ]
                    if let sig = GeminiThoughtSignatureStore.shared.signature(for: call.id) {
                        part["thoughtSignature"] = sig
                    }
                    return part
                }
                contents.append(["role": "model", "parts": parts])
                continue
            }
            var parts: [[String: Any]] = turn.images.map { img in
                [
                    "inlineData": [
                        "mimeType": img.mimeType,
                        "data": img.base64,
                    ]
                ]
            }
            if !turn.content.isEmpty {
                parts.append(["text": turn.content])
            }
            guard !parts.isEmpty else { continue }
            contents.append([
                "role": turn.role == "assistant" ? "model" : "user",
                "parts": parts,
            ])
        }

        var body: [String: Any] = ["contents": contents]
        if reasoningEffort != nil, Self.supportsGeminiThinking(modelID: normalizedModel) {
            body["generationConfig"] = [
                "thinkingConfig": [
                    "includeThoughts": true
                ]
            ]
        }
        if !tools.isEmpty && toolCallingMode != .disallowed {
            let sortedTools = tools.sorted { $0.name < $1.name }
            let declarations: [[String: Any]] = sortedTools.map { tool in
                [
                    "name": tool.name,
                    "description": tool.description,
                    "parameters": tool.parametersJSON,
                ]
            }
            body["tools"] = [["functionDeclarations": declarations]]
            body["toolConfig"] = [
                "functionCallingConfig": [
                    "mode": toolCallingMode == .required ? "ANY" : "AUTO"
                ]
            ]
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])

        let callID = UUID()
        let host = url.host ?? baseURL
        let path = url.path
        let startedAt = Date()
        continuation.yield(.networkCallStarted(id: callID, host: host, path: path))

        let metricsDelegate = ProviderTaskMetricsDelegate(
            callID: callID,
            host: host,
            path: path,
            startedAt: startedAt
        ) { metrics in
            continuation.yield(.networkMetricsCompleted(metrics))
        }

        let (bytes, response) = try await streamingSession.bytes(for: req, delegate: metricsDelegate)
        let ttfbMs = max(0, Int((Date().timeIntervalSince(startedAt) * 1000).rounded()))
        let httpStatus = (response as? HTTPURLResponse)?.statusCode
        continuation.yield(
            .networkConnected(
                NetworkCallMetrics(
                    id: callID,
                    host: host,
                    path: path,
                    httpStatus: httpStatus,
                    ttfbMs: ttfbMs,
                    isOnDevice: false,
                    startedAt: startedAt
                )
            )
        )
        try await validateStreamHTTP(response: response, bytes: bytes)

        for try await line in bytes.lines {
            if Task.isCancelled { break }
            guard line.hasPrefix("data:") else { continue }
            let jsonStr = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            guard let data = jsonStr.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }

            if let usage = obj["usageMetadata"] as? [String: Any] {
                let input = usage["promptTokenCount"] as? Int ?? 0
                let cached = usage["cachedContentTokenCount"] as? Int ?? 0
                let output = usage["candidatesTokenCount"] as? Int ?? 0
                let thoughts = usage["thoughtsTokenCount"] as? Int ?? 0
                if input > 0 || output > 0 || thoughts > 0 {
                    continuation.yield(.usage(input: input, cachedInput: cached, output: output, reasoning: thoughts))
                }
            }

            guard let candidates = obj["candidates"] as? [[String: Any]] else { continue }
            if candidates.first?["finishReason"] as? String == "MAX_TOKENS" { continuation.yield(.truncated) }
            guard let content = candidates.first?["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]] else { continue }

            for part in parts {
                if let text = part["text"] as? String, !text.isEmpty {
                    if (part["thought"] as? Bool) == true {
                        continuation.yield(.reasoning(text))
                    } else {
                        continuation.yield(.text(text))
                    }
                } else if let fnCall = part["functionCall"] as? [String: Any],
                          let name = fnCall["name"] as? String {
                    let callID = UUID().uuidString
                    if let sig = part["thoughtSignature"] as? String, !sig.isEmpty {
                        GeminiThoughtSignatureStore.shared.store(signature: sig, for: callID)
                    }
                    let argsObj = fnCall["args"] as? [String: Any] ?? [:]
                    let argsData = (try? JSONSerialization.data(withJSONObject: argsObj)) ?? Data("{}".utf8)
                    let argsStr = String(data: argsData, encoding: .utf8) ?? "{}"
                    continuation.yield(.toolCall(id: callID, name: name, argumentsDelta: argsStr))
                }
            }
        }
    }

    // MARK: - OpenAI & Custom OpenAI-Compatible SSE (Text + Reasoning + Vision + Tools + Usage)

    private static func streamOpenAICompatible(
        baseURL: String,
        modelID: String,
        apiKey: String,
        history: [ChatTurn],
        tools: [ProviderToolDefinition],
        toolCallingMode: ProviderToolCallingMode,
        reasoningEffort: ProviderReasoningEffort?,
        continuation: AsyncThrowingStream<ProviderStreamEvent, Error>.Continuation
    ) async throws {
        guard let url = URL(string: "\(baseURL)/chat/completions") else { throw ProviderClientError.invalidURL }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        // DeepSeek rejects tool conversations that leave out its earlier reasoning.
        let returnsReasoning = !tools.isEmpty && (baseURL + modelID).lowercased().contains("deepseek")
        let messagesPayload: [[String: Any]] = history.map { turn in
            if turn.role == "tool" {
                return [
                    "role": "tool",
                    "tool_call_id": turn.toolCallID ?? UUID().uuidString,
                    "content": turn.content,
                ]
            }
            if !turn.toolCalls.isEmpty {
                var msg: [String: Any] = [
                    "role": "assistant",
                    "tool_calls": turn.toolCalls.map { call in
                        [
                            "id": call.id,
                            "type": "function",
                            "function": [
                                "name": call.name,
                                "arguments": call.argumentsJSON,
                            ],
                        ] as [String: Any]
                    },
                ]
                msg["content"] = turn.content.isEmpty ? NSNull() : turn.content
                if returnsReasoning { msg["reasoning_content"] = turn.reasoningText }
                return msg
            }
            if turn.images.isEmpty {
                if returnsReasoning, turn.role == "assistant" {
                    return ["role": turn.role, "content": turn.content, "reasoning_content": turn.reasoningText]
                }
                return ["role": turn.role, "content": turn.content]
            }
            var parts: [[String: Any]] = []
            if !turn.content.isEmpty {
                parts.append(["type": "text", "text": turn.content])
            }
            for img in turn.images {
                parts.append([
                    "type": "image_url",
                    "image_url": ["url": "data:\(img.mimeType);base64,\(img.base64)"],
                ])
            }
            return ["role": turn.role, "content": parts]
        }

        var body: [String: Any] = [
            "model": modelID,
            "stream": true,
            "stream_options": ["include_usage": true],
            "messages": messagesPayload,
        ]
        let lowerBase = baseURL.lowercased()
        if let effort = reasoningEffort, (lowerBase.contains("openrouter.ai") || lowerBase.contains("kilo.ai")) {
            body["include_reasoning"] = true
            body["reasoning"] = ["effort": effort.rawValue]
        }
        if !tools.isEmpty && toolCallingMode != .disallowed {
            let sortedTools = tools.sorted { $0.name < $1.name }
            body["tools"] = sortedTools.map { tool in
                [
                    "type": "function",
                    "function": [
                        "name": tool.name,
                        "description": tool.description,
                        "parameters": tool.parametersJSON,
                    ],
                ] as [String: Any]
            }
            body["tool_choice"] = toolCallingMode == .required ? "required" : "auto"
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])

        let callID = UUID()
        let host = url.host ?? baseURL
        let path = url.path
        let startedAt = Date()
        continuation.yield(.networkCallStarted(id: callID, host: host, path: path))

        let metricsDelegate = ProviderTaskMetricsDelegate(
            callID: callID,
            host: host,
            path: path,
            startedAt: startedAt
        ) { metrics in
            continuation.yield(.networkMetricsCompleted(metrics))
        }

        let (bytes, response) = try await streamingSession.bytes(for: req, delegate: metricsDelegate)
        let ttfbMs = max(0, Int((Date().timeIntervalSince(startedAt) * 1000).rounded()))
        let httpStatus = (response as? HTTPURLResponse)?.statusCode
        continuation.yield(
            .networkConnected(
                NetworkCallMetrics(
                    id: callID,
                    host: host,
                    path: path,
                    httpStatus: httpStatus,
                    ttfbMs: ttfbMs,
                    isOnDevice: false,
                    startedAt: startedAt
                )
            )
        )
        try await validateStreamHTTP(response: response, bytes: bytes)

        var activeToolByIndex: [Int: (id: String, name: String)] = [:]
        var emittedArgsForToolID = Set<String>()
        var thinkParser = InlineThinkTagParser()

        let decoder = JSONDecoder()
        for try await line in bytes.lines {
            if Task.isCancelled { break }
            guard line.hasPrefix("data:") else { continue }
            let jsonStr = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            if jsonStr == "[DONE]" { break }

            guard let data = jsonStr.data(using: .utf8),
                  let chunk = try? decoder.decode(OpenAISSEChunkDTO.self, from: data) else { continue }

            if let usage = chunk.usage {
                let promptTokens = usage.prompt_tokens ?? 0
                let completionTokens = usage.completion_tokens ?? 0
                let cached = usage.prompt_tokens_details?.cached_tokens ?? 0
                let reasoning = usage.completion_tokens_details?.reasoning_tokens ?? 0
                if promptTokens > 0 || completionTokens > 0 {
                    continuation.yield(.usage(input: promptTokens, cachedInput: cached, output: completionTokens, reasoning: reasoning))
                }
            }

            if chunk.choices?.first?.finish_reason == "length" { continuation.yield(.truncated) }
            guard let delta = chunk.choices?.first?.delta else { continue }

            // Native reasoning_content / reasoning / reasoning_details fields (DeepSeek, OpenRouter, Kilo, Ollama, Qwen, xAI)
            if let reasoning = delta.reasoning_content ?? delta.reasoning, !reasoning.isEmpty {
                continuation.yield(.reasoning(reasoning))
            } else if let details = delta.reasoning_details, !details.isEmpty {
                for item in details {
                    let chunkText = item.text ?? item.summary ?? ""
                    if !chunkText.isEmpty {
                        continuation.yield(.reasoning(chunkText))
                    }
                }
            }

            if let content = delta.content, !content.isEmpty {
                let parsed = thinkParser.push(content)
                if !parsed.reasoning.isEmpty {
                    continuation.yield(.reasoning(parsed.reasoning))
                }
                if !parsed.text.isEmpty {
                    continuation.yield(.text(parsed.text))
                }
            }

            if let toolCallDeltas = delta.tool_calls {
                // Flush any buffered prose/reasoning BEFORE emitting tool calls so text is never
                // split across a tool-call boundary or emitted after `.toolCalls` in the transcript.
                let preToolFlush = thinkParser.flush()
                if !preToolFlush.reasoning.isEmpty {
                    continuation.yield(.reasoning(preToolFlush.reasoning))
                }
                if !preToolFlush.text.isEmpty {
                    continuation.yield(.text(preToolFlush.text))
                }
                for tc in toolCallDeltas {
                    let index = tc.index ?? 0
                    var current = activeToolByIndex[index] ?? (id: UUID().uuidString, name: "")
                    if let id = tc.id, !id.isEmpty {
                        current.id = id
                    }
                    if let fn = tc.function {
                        if let name = fn.name, !name.isEmpty {
                            current.name = name
                        }
                        activeToolByIndex[index] = current
                        let argsChunk = fn.arguments ?? ""
                        if !current.name.isEmpty && !argsChunk.isEmpty {
                            emittedArgsForToolID.insert(current.id)
                            continuation.yield(.toolCall(id: current.id, name: current.name, argumentsDelta: argsChunk))
                        }
                    } else {
                        activeToolByIndex[index] = current
                    }
                }
            }
        }

        // Flush any remaining buffered text BEFORE emitting zero-arg fallback tool calls
        // so trailing prose never lands after `.toolCalls`.
        if activeToolByIndex.isEmpty {
            let flushed = thinkParser.flush()
            if !flushed.reasoning.isEmpty {
                continuation.yield(.reasoning(flushed.reasoning))
            }
            if !flushed.text.isEmpty {
                continuation.yield(.text(flushed.text))
            }
        } else {
            let flushed = thinkParser.flush()
            if !flushed.reasoning.isEmpty {
                continuation.yield(.reasoning(flushed.reasoning))
            }
            // Ensure zero-argument tool calls (e.g. get_current_datetime where arguments == "") are still emitted
            for (_, tool) in activeToolByIndex.sorted(by: { $0.key < $1.key }) {
                if !tool.name.isEmpty && !emittedArgsForToolID.contains(tool.id) {
                    continuation.yield(.toolCall(id: tool.id, name: tool.name, argumentsDelta: "{}"))
                }
            }
        }
    }

    // MARK: - OpenAI Responses API SSE (Required for Sign in with ChatGPT / SIWC)

    private static func streamOpenAIResponses(
        baseURL: String,
        modelID: String,
        apiKey: String,
        history: [ChatTurn],
        tools: [ProviderToolDefinition],
        toolCallingMode: ProviderToolCallingMode,
        reasoningEffort: ProviderReasoningEffort?,
        continuation: AsyncThrowingStream<ProviderStreamEvent, Error>.Continuation
    ) async throws {
        guard let url = URL(string: "\(baseURL)/responses") else { throw ProviderClientError.invalidURL }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        var inputItems: [[String: Any]] = []
        for turn in history {
            if turn.role == "tool" {
                inputItems.append([
                    "type": "function_call_output",
                    "call_id": turn.toolCallID ?? UUID().uuidString,
                    "output": turn.content.isEmpty ? "(empty output)" : turn.content,
                ])
                continue
            }
            inputItems.append(contentsOf: Self.replayObjects(turn))
            if !turn.toolCalls.isEmpty {
                let trimmedText = turn.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedText.isEmpty {
                    inputItems.append([
                        "type": "message",
                        "role": "assistant",
                        "content": [["type": "output_text", "text": turn.content]],
                    ])
                }
                for call in turn.toolCalls {
                    inputItems.append([
                        "type": "function_call",
                        "call_id": call.id,
                        "name": call.name,
                        "arguments": call.argumentsJSON,
                    ])
                }
                continue
            }
            if turn.role == "assistant" {
                let trimmedTurn = turn.content.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedTurn.isEmpty else { continue }
                inputItems.append([
                    "type": "message",
                    "role": "assistant",
                    "content": [["type": "output_text", "text": turn.content]],
                ])
            } else if turn.images.isEmpty {
                let trimmedTurn = turn.content.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedTurn.isEmpty else { continue }
                inputItems.append([
                    "type": "message",
                    "role": "user",
                    "content": [["type": "input_text", "text": turn.content]],
                ])
            } else {
                var parts: [[String: Any]] = []
                if !turn.content.isEmpty {
                    parts.append([
                        "type": "input_text",
                        "text": turn.content,
                    ])
                }
                for img in turn.images {
                    parts.append([
                        "type": "input_image",
                        "image_url": "data:\(img.mimeType);base64,\(img.base64)",
                    ])
                }
                guard !parts.isEmpty else { continue }
                inputItems.append([
                    "type": "message",
                    "role": "user",
                    "content": parts,
                ])
            }
        }
        guard !inputItems.isEmpty else {
            throw ProviderClientError.httpError(400, "Cannot send an empty prompt history.")
        }

        // Official OpenAI SIWC contract: store MUST be false and stream MUST be true.
        // Request `reasoning.summary = "auto"` so Responses API emits live `response.reasoning_summary_text.delta`.
        var body: [String: Any] = [
            "model": modelID,
            "store": false,
            "stream": true,
            "input": inputItems,
        ]
        if let effort = reasoningEffort {
            body["reasoning"] = [
                "effort": effort.rawValue,
                "summary": "auto",
            ]
            body["include"] = ["reasoning.encrypted_content"]
        }
        if !tools.isEmpty && toolCallingMode != .disallowed {
            let sortedTools = tools.sorted { $0.name < $1.name }
            body["tools"] = sortedTools.map { tool in
                [
                    "type": "function",
                    "name": tool.name,
                    "description": tool.description,
                    "parameters": tool.parametersJSON,
                ] as [String: Any]
            }
            body["tool_choice"] = toolCallingMode == .required ? "required" : "auto"
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])

        let callID = UUID()
        let host = url.host ?? baseURL
        let path = url.path
        let startedAt = Date()
        continuation.yield(.networkCallStarted(id: callID, host: host, path: path))

        let metricsDelegate = ProviderTaskMetricsDelegate(
            callID: callID,
            host: host,
            path: path,
            startedAt: startedAt
        ) { metrics in
            continuation.yield(.networkMetricsCompleted(metrics))
        }

        let (bytes, response) = try await streamingSession.bytes(for: req, delegate: metricsDelegate)
        let ttfbMs = max(0, Int((Date().timeIntervalSince(startedAt) * 1000).rounded()))
        let httpStatus = (response as? HTTPURLResponse)?.statusCode
        continuation.yield(
            .networkConnected(
                NetworkCallMetrics(
                    id: callID,
                    host: host,
                    path: path,
                    httpStatus: httpStatus,
                    ttfbMs: ttfbMs,
                    isOnDevice: false,
                    startedAt: startedAt
                )
            )
        )
        try await validateStreamHTTP(response: response, bytes: bytes)

        var activeToolByItemID: [String: (callID: String, name: String)] = [:]
        var emittedArgsForItemID = Set<String>()
        var receivedAnyOutput = false
        var reachedEnd = false

        let decoder = JSONDecoder()
        for try await line in bytes.lines {
            if Task.isCancelled { break }
            guard line.hasPrefix("data:") else { continue }
            let jsonStr = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            if jsonStr == "[DONE]" { break }

            guard let data = jsonStr.data(using: .utf8),
                  let event = try? decoder.decode(OpenAIResponsesSSEEventDTO.self, from: data) else { continue }

            switch event.type {
            case "response.output_text.delta":
                if let delta = event.delta, !delta.isEmpty {
                    receivedAnyOutput = true
                    continuation.yield(.text(delta))
                }
            case "response.reasoning_summary_text.delta", "response.reasoning_text.delta", "response.reasoning.delta":
                if let delta = event.delta, !delta.isEmpty {
                    continuation.yield(.reasoning(delta))
                }
            case "response.output_item.added":
                if let item = event.item,
                   item.type == "function_call",
                   let itemID = item.id ?? item.call_id,
                   let callID = item.call_id ?? item.id,
                   let name = item.name, !name.isEmpty {
                    activeToolByItemID[itemID] = (callID: callID, name: name)
                }
            case "response.function_call_arguments.delta":
                if let itemID = event.item_id,
                   let active = activeToolByItemID[itemID],
                   let delta = event.delta, !delta.isEmpty {
                    receivedAnyOutput = true
                    emittedArgsForItemID.insert(itemID)
                    continuation.yield(.toolCall(id: active.callID, name: active.name, argumentsDelta: delta))
                }
            case "response.output_item.done":
                if let item = event.item, item.type == "reasoning",
                   let sealed = item.encrypted_content, !sealed.isEmpty {
                    // The item id is left out: with `store: false` the server has nothing to look up.
                    let summary = (item.summary ?? []).map { ["type": "summary_text", "text": $0.text ?? ""] }
                    Self.yieldReasoningBlock(
                        ["type": "reasoning", "summary": summary, "encrypted_content": sealed],
                        to: continuation
                    )
                }
                if let item = event.item,
                   item.type == "function_call",
                   let itemID = item.id ?? item.call_id,
                   let active = activeToolByItemID[itemID],
                   !emittedArgsForItemID.contains(itemID) {
                    receivedAnyOutput = true
                    let finalArgs = (item.arguments?.isEmpty == false) ? (item.arguments ?? "{}") : "{}"
                    emittedArgsForItemID.insert(itemID)
                    continuation.yield(.toolCall(id: active.callID, name: active.name, argumentsDelta: finalArgs))
                }
            case "response.completed":
                reachedEnd = true
                if let usage = event.response?.usage {
                    let input = usage.input_tokens ?? 0
                    let cached = usage.input_tokens_details?.cached_tokens ?? 0
                    let output = usage.output_tokens ?? 0
                    let reasoning = usage.output_tokens_details?.reasoning_tokens ?? 0
                    if input > 0 || output > 0 {
                        continuation.yield(.usage(input: input, cachedInput: cached, output: output, reasoning: reasoning))
                    }
                }
            case "response.failed":
                let code = event.response?.error?.code ?? "response_failed"
                let message = event.response?.error?.message ?? "OpenAI Responses stream failed."
                throw ProviderClientError.httpError(400, "\(code): \(message)")
            case "response.incomplete":
                reachedEnd = true
                let reason = event.response?.incomplete_details?.reason ?? "incomplete"
                if reason == "max_output_tokens" {
                    continuation.yield(.truncated)
                } else if !receivedAnyOutput {
                    throw ProviderClientError.httpError(400, "Response incomplete: \(reason)")
                }
            case "error":
                let code = event.error?.code ?? event.code ?? "stream_error"
                let message = event.error?.message ?? event.message ?? "OpenAI stream error."
                throw ProviderClientError.httpError(400, "\(code): \(message)")
            default:
                break
            }
        }
        try Task.checkCancellation()
        if !reachedEnd { throw URLError(.networkConnectionLost) }

        for (itemID, tool) in activeToolByItemID {
            if !tool.name.isEmpty && !emittedArgsForItemID.contains(itemID) {
                continuation.yield(.toolCall(id: tool.callID, name: tool.name, argumentsDelta: "{}"))
            }
        }
    }

    // MARK: - Helpers

    private static func validateHTTP(response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200...299).contains(http.statusCode) else {
            let bodyText = String(data: data, encoding: .utf8) ?? "Request failed"
            let urlDesc = http.url?.absoluteString ?? "unknown"
            logger.error("HTTP \(http.statusCode) from \(urlDesc, privacy: .public): \(String(bodyText.prefix(1024)), privacy: .public)")
            throw ProviderClientError.httpError(http.statusCode, String(bodyText.prefix(1024)))
        }
    }

    /// How a Claude model accepts a request to think.
    enum ClaudeThinking { case none, budget, adaptive }

    /// Major and minor version in a Claude model ID: `claude-opus-4-8` is (4, 8), `claude-sonnet-4-20250514` is (4, 0).
    static func claudeVersion(of modelID: String) -> (major: Int, minor: Int)? {
        let lower = modelID.lowercased()
        guard let start = lower.range(of: "claude")?.upperBound else { return nil }
        let parts = lower[start...].split(whereSeparator: { "-.@:_".contains($0) })
        guard let first = parts.firstIndex(where: { $0.count <= 2 && Int($0) != nil }), let major = Int(parts[first]) else { return nil }
        let next = parts.index(after: first)
        let minor = next < parts.endIndex && parts[next].count <= 2 ? Int(parts[next]) ?? 0 : 0
        return (major, minor)
    }

    /// Claude 4.6 and later take adaptive thinking (4.7 and later refuse a token budget); 3.7 to 4.5 take a budget.
    static func claudeThinking(modelID: String) -> ClaudeThinking {
        guard let version = claudeVersion(of: modelID) else { return .none }
        if version >= (4, 6) { return .adaptive }
        return version >= (3, 7) ? .budget : .none
    }

    /// Output limit per answer, high enough that a large file write is not cut off.
    static func anthropicMaxTokens(for modelID: String) -> Int {
        switch claudeThinking(modelID: modelID) {
        case .adaptive: 64_000
        case .budget: 16_384
        case .none: 8_192
        }
    }

    /// Models with a thinking budget need the reasoning behind an unfinished tool call sent back with its results.
    private static func canThink(after history: [ChatTurn]) -> Bool {
        guard history.last?.role == "tool", let caller = history.last(where: { $0.role == "assistant" }) else { return true }
        return caller.replay != nil
    }

    private static func replayObjects(_ turn: ChatTurn) -> [[String: Any]] {
        (turn.replay?.blocks ?? []).compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
    }

    private static func yieldReasoningBlock(
        _ object: [String: Any],
        to continuation: AsyncThrowingStream<ProviderStreamEvent, Error>.Continuation
    ) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        continuation.yield(.reasoningBlock(String(decoding: data, as: UTF8.self)))
    }

    private static func supportsGeminiThinking(modelID: String) -> Bool {
        let lower = modelID.lowercased()
        return lower.contains("gemini-2.5") || lower.contains("gemini-3") || lower.contains("gemini-4") || lower.contains("thinking")
    }

    private static func validateStreamHTTP(response: URLResponse, bytes: URLSession.AsyncBytes) async throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200...299).contains(http.statusCode) else {
            if let retryHeader = http.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespacesAndNewlines),
               let seconds = Double(retryHeader) {
                ProviderRetryHintStore.shared.recordRetryAfter(seconds: seconds)
            }
            var collected = ""
            for try await line in bytes.lines {
                collected += line
                if collected.count > 2048 { break }
            }
            let urlDesc = http.url?.absoluteString ?? "unknown"
            let detail = collected.isEmpty ? "Request failed" : String(collected.prefix(2048))
            logger.error("Stream HTTP \(http.statusCode) from \(urlDesc, privacy: .public): \(detail, privacy: .public)")
            throw ProviderClientError.httpError(http.statusCode, detail)
        }
    }

    private static func parseOpenAIOrAnthropicModels(from data: Data) -> [String] {
        // OpenAI Sign in with ChatGPT returns { "models": [{ "slug", "visibility": "list" }] } in server order.
        if let siwc = try? JSONDecoder().decode(SIWCModelListResponseDTO.self, from: data), !siwc.models.isEmpty {
            let listed = siwc.models
                .filter { ($0.visibility ?? "list") == "list" }
                .compactMap(\.resolvedID)
            if !listed.isEmpty { return listed }
            let all = siwc.models.compactMap(\.resolvedID)
            if !all.isEmpty { return all }
        }
        if let response = try? JSONDecoder().decode(ModelListResponseDTO.self, from: data), !response.data.isEmpty {
            return response.data.map(\.id).sorted()
        }
        // Fallback JSON extraction in case a provider includes non-standard fields in `models` or `data`.
        if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let models = root["models"] as? [[String: Any]] {
                let listed = models.compactMap { item -> String? in
                    let vis = (item["visibility"] as? String) ?? "list"
                    guard vis == "list" else { return nil }
                    return (item["slug"] as? String) ?? (item["id"] as? String)
                }
                if !listed.isEmpty { return listed }
                let all = models.compactMap { ($0["slug"] as? String) ?? ($0["id"] as? String) }
                if !all.isEmpty { return all }
            }
            if let items = root["data"] as? [[String: Any]] {
                let ids = items.compactMap { ($0["id"] as? String) ?? ($0["slug"] as? String) }.sorted()
                if !ids.isEmpty { return ids }
            }
        }
        return []
    }

    private static func parseGeminiModels(from data: Data) -> [String] {
        guard let response = try? JSONDecoder().decode(GeminiModelListResponseDTO.self, from: data) else { return [] }
        return response.models.compactMap { entry -> String? in
            let methods = entry.supportedGenerationMethods ?? []
            guard methods.isEmpty || methods.contains("generateContent") else { return nil }
            return entry.name.hasPrefix("models/") ? String(entry.name.dropFirst(7)) : entry.name
        }.sorted()
    }
}

// MARK: - Strongly-Typed Codable DTOs for Provider Discovery & SSE Streaming

private nonisolated struct SIWCModelListResponseDTO: Decodable {
    struct Item: Decodable {
        let slug: String?
        let id: String?
        let visibility: String?

        var resolvedID: String? {
            if let slug, !slug.isEmpty { return slug }
            if let id, !id.isEmpty { return id }
            return nil
        }
    }
    let models: [Item]
}

private nonisolated struct ModelListResponseDTO: Decodable {
    struct Item: Decodable { let id: String }
    let data: [Item]
}

private nonisolated struct OpenAIResponsesSSEEventDTO: Decodable {
    struct APIError: Decodable {
        let code: String?
        let message: String?
    }
    struct IncompleteDetails: Decodable {
        let reason: String?
    }
    struct Usage: Decodable {
        struct InputDetails: Decodable { let cached_tokens: Int? }
        struct OutputDetails: Decodable { let reasoning_tokens: Int? }
        let input_tokens: Int?
        let output_tokens: Int?
        let input_tokens_details: InputDetails?
        let output_tokens_details: OutputDetails?
    }
    struct ResponsePayload: Decodable {
        let usage: Usage?
        let error: APIError?
        let incomplete_details: IncompleteDetails?
    }
    struct OutputItem: Decodable {
        struct Summary: Decodable { let text: String? }
        let summary: [Summary]?
        let encrypted_content: String?
        let id: String?
        let type: String?
        let call_id: String?
        let name: String?
        let arguments: String?
    }
    let type: String
    let delta: String?
    let item_id: String?
    let item: OutputItem?
    let response: ResponsePayload?
    let error: APIError?
    let code: String?
    let message: String?
}

private nonisolated struct GeminiModelListResponseDTO: Decodable {
    struct Item: Decodable {
        let name: String
        let supportedGenerationMethods: [String]?
    }
    let models: [Item]
}

private nonisolated struct AnthropicSSEEventDTO: Decodable {
    struct Message: Decodable { let usage: Usage? }
    struct Usage: Decodable {
        let input_tokens: Int?
        let cache_read_input_tokens: Int?
        let output_tokens: Int?
    }
    struct ContentBlock: Decodable {
        let type: String?
        let id: String?
        let name: String?
        let thinking: String?
        let signature: String?
        let data: String?
    }
    struct StreamError: Decodable {
        let type: String?
        let message: String?
    }
    struct Delta: Decodable {
        let type: String?
        let text: String?
        let thinking: String?
        let partial_json: String?
        let signature: String?
        let stop_reason: String?
    }
    let type: String
    let index: Int?
    let message: Message?
    let usage: Usage?
    let error: StreamError?
    let content_block: ContentBlock?
    let delta: Delta?
}

private nonisolated struct OpenAISSEChunkDTO: Decodable {
    struct Usage: Decodable {
        struct PromptDetails: Decodable { let cached_tokens: Int? }
        struct CompletionDetails: Decodable { let reasoning_tokens: Int? }
        let prompt_tokens: Int?
        let completion_tokens: Int?
        let prompt_tokens_details: PromptDetails?
        let completion_tokens_details: CompletionDetails?
    }
    struct Choice: Decodable {
        struct Delta: Decodable {
            struct ToolCall: Decodable {
                struct Function: Decodable {
                    let name: String?
                    let arguments: String?
                }
                let index: Int?
                let id: String?
                let function: Function?
            }
            struct ReasoningDetail: Decodable {
                let type: String?
                let text: String?
                let summary: String?
            }
            let content: String?
            let reasoning: String?
            let reasoning_content: String?
            let reasoning_details: [ReasoningDetail]?
            let tool_calls: [ToolCall]?
        }
        let delta: Delta?
        let finish_reason: String?
    }
    let usage: Usage?
    let choices: [Choice]?
}
