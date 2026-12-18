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

nonisolated enum ProviderStreamEvent: Sendable {
    case networkCallStarted(id: UUID, host: String, path: String)
    case networkConnected(NetworkCallMetrics)
    case networkMetricsCompleted(NetworkCallMetrics)
    case reasoning(String)
    case text(String)
    case toolCall(id: String, name: String, argumentsDelta: String)
    case usage(input: Int, cachedInput: Int, output: Int, reasoning: Int)
}

nonisolated struct ChatTurn: Sendable {
    let role: String // "user", "assistant", or "tool"
    let content: String
    let images: [ChatImagePayload]
    let toolCalls: [ChatToolCall]
    let toolCallID: String?
    let toolName: String?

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

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid provider Base URL."
        case .missingAPIKey(let name):
            return "Missing API key for \(name). Add it in Settings → Providers."
        case .httpError(let code, let detail):
            return "HTTP \(code): \(detail)"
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
    private var insideThink = false
    private var buffer = ""

    mutating func push(_ chunk: String) -> (reasoning: String, text: String) {
        buffer += chunk
        var reasoningOut = ""
        var textOut = ""

        while !buffer.isEmpty {
            if insideThink {
                if let closeRange = buffer.range(of: "</think>") {
                    reasoningOut += buffer[..<closeRange.lowerBound]
                    buffer.removeSubrange(..<closeRange.upperBound)
                    insideThink = false
                } else {
                    let safeCount = max(0, buffer.count - 8)
                    if safeCount > 0 {
                        let splitIdx = buffer.index(buffer.startIndex, offsetBy: safeCount)
                        reasoningOut += buffer[..<splitIdx]
                        buffer.removeSubrange(..<splitIdx)
                    }
                    break
                }
            } else {
                if let openRange = buffer.range(of: "<think>") {
                    textOut += buffer[..<openRange.lowerBound]
                    buffer.removeSubrange(..<openRange.upperBound)
                    insideThink = true
                } else {
                    let safeCount = max(0, buffer.count - 7)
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

nonisolated enum ProviderClient {

    // MARK: - Live Connection Test & Model Discovery

    static func testAndFetchModels(
        kind: ProviderKind,
        baseURL: String,
        apiKey: String?
    ) async -> ProviderConnectionResult {
        let cleanBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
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
                let (data, response) = try await URLSession.shared.data(for: req)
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
                let (data, response) = try await URLSession.shared.data(for: req)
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
                if !trimmedKey.isEmpty {
                    req.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
                }
                let (data, response) = try await URLSession.shared.data(for: req)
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
        toolCallingMode: ProviderToolCallingMode = .allowed
    ) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let cleanBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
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
        continuation: AsyncThrowingStream<ProviderStreamEvent, Error>.Continuation
    ) async throws {
        guard let url = URL(string: "\(baseURL)/messages") else { throw ProviderClientError.invalidURL }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

        let messagesPayload: [[String: Any]] = history.map { turn in
            if turn.role == "tool" {
                return [
                    "role": "user",
                    "content": [
                        [
                            "type": "tool_result",
                            "tool_use_id": turn.toolCallID ?? UUID().uuidString,
                            "content": turn.content,
                        ]
                    ],
                ]
            }
            if !turn.toolCalls.isEmpty {
                var blocks: [[String: Any]] = []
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
                return ["role": "assistant", "content": blocks]
            }
            if turn.images.isEmpty {
                return ["role": turn.role, "content": turn.content]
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
            return ["role": turn.role, "content": blocks]
        }

        var body: [String: Any] = [
            "model": modelID,
            "max_tokens": 4096,
            "stream": true,
            "messages": messagesPayload,
        ]
        if !tools.isEmpty && toolCallingMode != .disallowed {
            body["tools"] = tools.map { tool in
                [
                    "name": tool.name,
                    "description": tool.description,
                    "input_schema": tool.parametersJSON,
                ] as [String: Any]
            }
            body["tool_choice"] = [
                "type": toolCallingMode == .required ? "any" : "auto"
            ]
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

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

        let (bytes, response) = try await URLSession.shared.bytes(for: req, delegate: metricsDelegate)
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

        for try await line in bytes.lines {
            if Task.isCancelled { break }
            guard line.hasPrefix("data:") else { continue }
            let jsonStr = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            guard let data = jsonStr.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String else { continue }

            if type == "message_start",
               let msg = obj["message"] as? [String: Any],
               let usage = msg["usage"] as? [String: Any] {
                inputTokens = usage["input_tokens"] as? Int ?? inputTokens
                cachedInputTokens = usage["cache_read_input_tokens"] as? Int ?? cachedInputTokens
                continuation.yield(.usage(input: inputTokens, cachedInput: cachedInputTokens, output: outputTokens, reasoning: reasoningChars / 4))
            } else if type == "message_delta",
                      let usage = obj["usage"] as? [String: Any] {
                outputTokens = usage["output_tokens"] as? Int ?? outputTokens
                continuation.yield(.usage(input: inputTokens, cachedInput: cachedInputTokens, output: outputTokens, reasoning: reasoningChars / 4))
            } else if type == "content_block_start",
                      let index = obj["index"] as? Int,
                      let block = obj["content_block"] as? [String: Any],
                      (block["type"] as? String) == "tool_use",
                      let id = block["id"] as? String,
                      let name = block["name"] as? String {
                activeToolByBlockIndex[index] = (id, name)
            } else if type == "content_block_delta",
                      let delta = obj["delta"] as? [String: Any] {
                let deltaType = delta["type"] as? String
                if deltaType == "thinking_delta", let thinking = delta["thinking"] as? String, !thinking.isEmpty {
                    reasoningChars += thinking.count
                    continuation.yield(.reasoning(thinking))
                } else if let text = delta["text"] as? String {
                    continuation.yield(.text(text))
                } else if deltaType == "input_json_delta",
                          let partialJSON = delta["partial_json"] as? String,
                          let index = obj["index"] as? Int,
                          let active = activeToolByBlockIndex[index] {
                    if !partialJSON.isEmpty {
                        emittedArgsForBlockIndex.insert(index)
                        continuation.yield(.toolCall(id: active.id, name: active.name, argumentsDelta: partialJSON))
                    }
                }
            } else if type == "content_block_stop",
                      let index = obj["index"] as? Int {
                if let active = activeToolByBlockIndex.removeValue(forKey: index),
                   !emittedArgsForBlockIndex.contains(index) {
                    continuation.yield(.toolCall(id: active.id, name: active.name, argumentsDelta: "{}"))
                }
            } else if type == "message_stop" {
                break
            }
        }
    }

    // MARK: - Google Gemini SSE (Text + Thoughts + Vision + Native Function Calling + Usage)

    private static func streamGemini(
        baseURL: String,
        modelID: String,
        apiKey: String,
        history: [ChatTurn],
        tools: [ProviderToolDefinition],
        toolCallingMode: ProviderToolCallingMode,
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

        let contents: [[String: Any]] = history.map { turn in
            if turn.role == "tool" {
                return [
                    "role": "user",
                    "parts": [
                        [
                            "functionResponse": [
                                "name": turn.toolName ?? "tool",
                                "response": ["result": turn.content],
                            ]
                        ]
                    ],
                ]
            }
            if !turn.toolCalls.isEmpty {
                let parts: [[String: Any]] = turn.toolCalls.map { call in
                    let argsObj = (try? JSONSerialization.jsonObject(
                        with: Data(call.argumentsJSON.utf8)
                    ) as? [String: Any]) ?? [:]
                    return [
                        "functionCall": [
                            "name": call.name,
                            "args": argsObj,
                        ]
                    ]
                }
                return ["role": "model", "parts": parts]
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
            return [
                "role": turn.role == "assistant" ? "model" : "user",
                "parts": parts,
            ]
        }

        var body: [String: Any] = ["contents": contents]
        if !tools.isEmpty && toolCallingMode != .disallowed {
            let declarations: [[String: Any]] = tools.map { tool in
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
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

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

        let (bytes, response) = try await URLSession.shared.bytes(for: req, delegate: metricsDelegate)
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

            guard let candidates = obj["candidates"] as? [[String: Any]],
                  let content = candidates.first?["content"] as? [String: Any],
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
                    let argsObj = fnCall["args"] as? [String: Any] ?? [:]
                    let argsData = (try? JSONSerialization.data(withJSONObject: argsObj)) ?? Data("{}".utf8)
                    let argsStr = String(data: argsData, encoding: .utf8) ?? "{}"
                    continuation.yield(.toolCall(id: UUID().uuidString, name: name, argumentsDelta: argsStr))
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
        continuation: AsyncThrowingStream<ProviderStreamEvent, Error>.Continuation
    ) async throws {
        guard let url = URL(string: "\(baseURL)/chat/completions") else { throw ProviderClientError.invalidURL }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        if !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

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
                return msg
            }
            if turn.images.isEmpty {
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
        if !tools.isEmpty && toolCallingMode != .disallowed {
            body["tools"] = tools.map { tool in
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
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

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

        let (bytes, response) = try await URLSession.shared.bytes(for: req, delegate: metricsDelegate)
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

        for try await line in bytes.lines {
            if Task.isCancelled { break }
            guard line.hasPrefix("data:") else { continue }
            let jsonStr = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            if jsonStr == "[DONE]" { break }

            guard let data = jsonStr.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }

            if let usage = obj["usage"] as? [String: Any] {
                let promptTokens = usage["prompt_tokens"] as? Int ?? 0
                let completionTokens = usage["completion_tokens"] as? Int ?? 0
                let promptDetails = usage["prompt_tokens_details"] as? [String: Any]
                let completionDetails = usage["completion_tokens_details"] as? [String: Any]
                let cached = promptDetails?["cached_tokens"] as? Int ?? 0
                let reasoning = completionDetails?["reasoning_tokens"] as? Int ?? 0
                if promptTokens > 0 || completionTokens > 0 {
                    continuation.yield(.usage(input: promptTokens, cachedInput: cached, output: completionTokens, reasoning: reasoning))
                }
            }

            guard let choices = obj["choices"] as? [[String: Any]],
                  let delta = choices.first?["delta"] as? [String: Any] else { continue }

            // Native reasoning_content / reasoning fields (DeepSeek, OpenRouter, Ollama, Qwen, xAI)
            if let reasoning = (delta["reasoning_content"] as? String) ?? (delta["reasoning"] as? String),
               !reasoning.isEmpty {
                continuation.yield(.reasoning(reasoning))
            }

            if let content = delta["content"] as? String, !content.isEmpty {
                let parsed = thinkParser.push(content)
                if !parsed.reasoning.isEmpty {
                    continuation.yield(.reasoning(parsed.reasoning))
                }
                if !parsed.text.isEmpty {
                    continuation.yield(.text(parsed.text))
                }
            }

            if let toolCallDeltas = delta["tool_calls"] as? [[String: Any]] {
                for tc in toolCallDeltas {
                    let index = tc["index"] as? Int ?? 0
                    var current = activeToolByIndex[index] ?? (id: UUID().uuidString, name: "")
                    if let id = tc["id"] as? String, !id.isEmpty {
                        current.id = id
                    }
                    if let fn = tc["function"] as? [String: Any] {
                        if let name = fn["name"] as? String, !name.isEmpty {
                            current.name = name
                        }
                        activeToolByIndex[index] = current
                        let argsChunk = fn["arguments"] as? String ?? ""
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

        // Ensure zero-argument tool calls (e.g. get_current_datetime where arguments == "") are still emitted
        for (_, tool) in activeToolByIndex.sorted(by: { $0.key < $1.key }) {
            if !tool.name.isEmpty && !emittedArgsForToolID.contains(tool.id) {
                continuation.yield(.toolCall(id: tool.id, name: tool.name, argumentsDelta: "{}"))
            }
        }

        let flushed = thinkParser.flush()
        if !flushed.reasoning.isEmpty {
            continuation.yield(.reasoning(flushed.reasoning))
        }
        if !flushed.text.isEmpty {
            continuation.yield(.text(flushed.text))
        }
    }

    // MARK: - Helpers

    private static func validateHTTP(response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200...299).contains(http.statusCode) else {
            let bodyText = String(data: data, encoding: .utf8) ?? "Request failed"
            throw ProviderClientError.httpError(http.statusCode, String(bodyText.prefix(240)))
        }
    }

    private static func validateStreamHTTP(response: URLResponse, bytes: URLSession.AsyncBytes) async throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200...299).contains(http.statusCode) else {
            var collected = ""
            for try await line in bytes.lines {
                collected += line
                if collected.count > 240 { break }
            }
            throw ProviderClientError.httpError(http.statusCode, collected.isEmpty ? "Request failed" : collected)
        }
    }

    private static func parseOpenAIOrAnthropicModels(from data: Data) -> [String] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["data"] as? [[String: Any]] else { return [] }
        return list.compactMap { $0["id"] as? String }.sorted()
    }

    private static func parseGeminiModels(from data: Data) -> [String] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["models"] as? [[String: Any]] else { return [] }
        return list.compactMap { entry -> String? in
            guard let name = entry["name"] as? String else { return nil }
            let methods = entry["supportedGenerationMethods"] as? [String] ?? []
            guard methods.isEmpty || methods.contains("generateContent") else { return nil }
            return name.hasPrefix("models/") ? String(name.dropFirst(7)) : name
        }.sorted()
    }
}
