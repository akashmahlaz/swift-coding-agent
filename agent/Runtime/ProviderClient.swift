//
//  ProviderClient.swift
//  agent
//

import Foundation

nonisolated struct ChatImagePayload: Sendable {
    let mimeType: String
    let base64: String
}

nonisolated struct ChatTurn: Sendable {
    let role: String // "user" or "assistant"
    let content: String
    let images: [ChatImagePayload]

    init(role: String, content: String, images: [ChatImagePayload] = []) {
        self.role = role
        self.content = content
        self.images = images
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

    // MARK: - Direct Streaming (Zero System Prompt, Multimodal Vision Ready)

    static func stream(
        kind: ProviderKind,
        providerName: String,
        baseURL: String,
        modelID: String,
        apiKey: String?,
        history: [ChatTurn]
    ) -> AsyncThrowingStream<String, Error> {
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
                        try await streamAnthropic(baseURL: cleanBase, modelID: modelID, apiKey: trimmedKey, history: history, continuation: continuation)
                    case .googleGemini:
                        try await streamGemini(baseURL: cleanBase, modelID: modelID, apiKey: trimmedKey, history: history, continuation: continuation)
                    case .openAI, .custom:
                        try await streamOpenAICompatible(baseURL: cleanBase, modelID: modelID, apiKey: trimmedKey, history: history, continuation: continuation)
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

    // MARK: - Anthropic SSE (Text + Vision)

    private static func streamAnthropic(
        baseURL: String,
        modelID: String,
        apiKey: String,
        history: [ChatTurn],
        continuation: AsyncThrowingStream<String, Error>.Continuation
    ) async throws {
        guard let url = URL(string: "\(baseURL)/messages") else { throw ProviderClientError.invalidURL }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

        let messagesPayload: [[String: Any]] = history.map { turn in
            if turn.images.isEmpty {
                return ["role": turn.role, "content": turn.content]
            }
            var blocks: [[String: Any]] = turn.images.map { img in
                [
                    "type": "image",
                    "source": [
                        "type": "base64",
                        "media_type": img.mimeType,
                        "data": img.base64
                    ]
                ]
            }
            if !turn.content.isEmpty {
                blocks.append(["type": "text", "text": turn.content])
            }
            return ["role": turn.role, "content": blocks]
        }

        let body: [String: Any] = [
            "model": modelID,
            "max_tokens": 4096,
            "stream": true,
            "messages": messagesPayload
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await URLSession.shared.bytes(for: req)
        try await validateStreamHTTP(response: response, bytes: bytes)

        for try await line in bytes.lines {
            if Task.isCancelled { break }
            guard line.hasPrefix("data: ") else { continue }
            let jsonStr = String(line.dropFirst(6))
            guard let data = jsonStr.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String else { continue }

            if type == "content_block_delta",
               let delta = obj["delta"] as? [String: Any],
               let text = delta["text"] as? String {
                continuation.yield(text)
            }
        }
    }

    // MARK: - Google Gemini SSE (Text + Vision)

    private static func streamGemini(
        baseURL: String,
        modelID: String,
        apiKey: String,
        history: [ChatTurn],
        continuation: AsyncThrowingStream<String, Error>.Continuation
    ) async throws {
        let normalizedModel = modelID.hasPrefix("models/") ? String(modelID.dropFirst(7)) : modelID
        guard var components = URLComponents(string: "\(baseURL)/models/\(normalizedModel):streamGenerateContent") else {
            throw ProviderClientError.invalidURL
        }
        components.queryItems = [
            URLQueryItem(name: "alt", value: "sse"),
            URLQueryItem(name: "key", value: apiKey)
        ]
        guard let url = components.url else { throw ProviderClientError.invalidURL }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let contents: [[String: Any]] = history.map { turn in
            var parts: [[String: Any]] = turn.images.map { img in
                [
                    "inlineData": [
                        "mimeType": img.mimeType,
                        "data": img.base64
                    ]
                ]
            }
            if !turn.content.isEmpty {
                parts.append(["text": turn.content])
            }
            return [
                "role": turn.role == "assistant" ? "model" : "user",
                "parts": parts
            ]
        }

        let body: [String: Any] = ["contents": contents]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await URLSession.shared.bytes(for: req)
        try await validateStreamHTTP(response: response, bytes: bytes)

        for try await line in bytes.lines {
            if Task.isCancelled { break }
            guard line.hasPrefix("data: ") else { continue }
            let jsonStr = String(line.dropFirst(6))
            guard let data = jsonStr.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let candidates = obj["candidates"] as? [[String: Any]],
                  let content = candidates.first?["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]] else { continue }

            for part in parts {
                if let text = part["text"] as? String {
                    continuation.yield(text)
                }
            }
        }
    }

    // MARK: - OpenAI & Custom OpenAI-Compatible SSE (Text + Vision)

    private static func streamOpenAICompatible(
        baseURL: String,
        modelID: String,
        apiKey: String,
        history: [ChatTurn],
        continuation: AsyncThrowingStream<String, Error>.Continuation
    ) async throws {
        guard let url = URL(string: "\(baseURL)/chat/completions") else { throw ProviderClientError.invalidURL }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        let messagesPayload: [[String: Any]] = history.map { turn in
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
                    "image_url": ["url": "data:\(img.mimeType);base64,\(img.base64)"]
                ])
            }
            return ["role": turn.role, "content": parts]
        }

        let body: [String: Any] = [
            "model": modelID,
            "stream": true,
            "messages": messagesPayload
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await URLSession.shared.bytes(for: req)
        try await validateStreamHTTP(response: response, bytes: bytes)

        for try await line in bytes.lines {
            if Task.isCancelled { break }
            guard line.hasPrefix("data: ") else { continue }
            let jsonStr = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            if jsonStr == "[DONE]" { break }

            guard let data = jsonStr.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = obj["choices"] as? [[String: Any]],
                  let delta = choices.first?["delta"] as? [String: Any],
                  let content = delta["content"] as? String else { continue }

            continuation.yield(content)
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
