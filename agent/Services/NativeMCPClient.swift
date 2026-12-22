//
//  NativeMCPClient.swift
//  agent
//

import Darwin
import Foundation
import FoundationModels
import os

// MARK: - Zero-Dependency Native Model Context Protocol (MCP) Client (stdio + Streamable HTTP)
//
// PERMANENT ARCHITECTURE RULES:
// 1. ZERO THIRD-PARTY DEPENDENCIES: Built strictly on Apple Foundation (`Process`, `Pipe`,
//    `URLSession`, `OSAllocatedUnfairLock`, `os.Logger`, `FoundationModels`).
// 2. ZERO REPO POLLUTION: Server configurations live exclusively in
//    `~/Library/Application Support/akash.silicon/mcp-servers.json` — never in user repositories.
// 3. ZERO SYSTEM PROMPT: Discovered MCP tools bridge dynamically into `FoundationModels.Tool`
//    (`DynamicMCPTool`) with lossless JSON Schema passthrough in `AgentToolRegistry`.

nonisolated struct MCPServerConfig: Codable, Identifiable, Equatable, Sendable {
    enum Transport: Codable, Equatable, Sendable {
        case stdio(command: String, args: [String], env: [String: String]? = nil)
        case streamableHTTP(url: String, headers: [String: String]? = nil)
    }

    let id: String
    var displayName: String
    var transport: Transport
    var enabled: Bool

    init(
        id: String,
        displayName: String? = nil,
        transport: Transport,
        enabled: Bool = true
    ) {
        self.id = id
        self.displayName = displayName ?? id
        self.transport = transport
        self.enabled = enabled
    }
}

nonisolated struct MCPToolDescriptor: Sendable {
    let serverID: String
    let remoteName: String
    let exposedName: String
    let description: String
    /// Raw JSON-encoded `inputSchema` from the MCP server (losslessly passed to external providers).
    let rawInputSchemaData: Data
}

// MARK: - Dynamic FoundationModels.Tool Bridge for MCP Tools

nonisolated struct DynamicMCPTool: FoundationModels.Tool {
    let descriptor: MCPToolDescriptor

    var name: String { descriptor.exposedName }
    var description: String { descriptor.description }

    var parameters: GenerationSchema {
        Self.buildGenerationSchema(
            toolName: descriptor.exposedName,
            rawSchemaData: descriptor.rawInputSchemaData
        )
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let rawJSON = arguments.jsonString
        let parsedArgs: [String: Any] = {
            guard let data = rawJSON.data(using: .utf8),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return [:]
            }
            return dict
        }()
        return await NativeMCPRegistry.shared.callTool(
            serverID: descriptor.serverID,
            remoteToolName: descriptor.remoteName,
            arguments: parsedArgs
        )
    }

    private static func buildGenerationSchema(toolName: String, rawSchemaData: Data) -> GenerationSchema {
        var props: [DynamicGenerationSchema.Property] = []

        if let dict = try? JSONSerialization.jsonObject(with: rawSchemaData) as? [String: Any],
           let properties = dict["properties"] as? [String: [String: Any]] {
            let requiredSet = Set((dict["required"] as? [String]) ?? [])
            for key in properties.keys.sorted() {
                let propSpec = properties[key] ?? [:]
                let propDesc = (propSpec["description"] as? String) ?? ""
                let jsonType = (propSpec["type"] as? String)?.lowercased() ?? "string"
                let isOptional = !requiredSet.contains(key)

                let schema: DynamicGenerationSchema
                switch jsonType {
                case "integer":
                    schema = DynamicGenerationSchema(type: Int.self)
                case "number":
                    schema = DynamicGenerationSchema(type: Double.self)
                case "boolean":
                    schema = DynamicGenerationSchema(type: Bool.self)
                default:
                    schema = DynamicGenerationSchema(type: String.self)
                }

                props.append(
                    .init(
                        name: key,
                        description: propDesc.isEmpty ? nil : propDesc,
                        schema: schema,
                        isOptional: isOptional
                    )
                )
            }
        }

        let safeRootName = toolName.replacingOccurrences(of: "-", with: "_") + "_Args"
        let root = DynamicGenerationSchema(
            name: safeRootName,
            description: "MCP tool arguments for \(toolName).",
            properties: props
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }
}

// MARK: - Single MCP Server Connection Actor (stdio or Streamable HTTP)

actor NativeMCPConnection {
    private static let protocolVersion = "2025-03-26"
    private static let logger = Logger(subsystem: "akash.silicon", category: "NativeMCP")
    private nonisolated static let activeStdioPIDsLock = OSAllocatedUnfairLock<Set<pid_t>>(initialState: [])

    /// Synchronous process teardown for `applicationWillTerminate` so no orphan stdio MCP servers survive app quit.
    nonisolated static func terminateAllTrackedProcesses() {
        let pids = activeStdioPIDsLock.withLock { set -> [pid_t] in
            let list = Array(set)
            set.removeAll(keepingCapacity: false)
            return list
        }
        for pid in pids where pid > 0 {
            _ = kill(pid, SIGTERM)
        }
    }

    let config: MCPServerConfig

    private var process: Process?
    /// Retained pipes so ARC never closes underlying file descriptors while the connection is active.
    private var inPipe: Pipe?
    private var outPipe: Pipe?
    private var stdinHandle: FileHandle?
    private var stdoutFD: Int32 = -1
    private var stdoutBuffer = Data()
    private var httpSessionID: String?
    private var nextRequestID: Int = 1
    private var isInitialized: Bool = false
    /// Coalesces concurrent `ensureConnected()` callers so parallel cold tool calls don't kill each other's process.
    private var connectTask: Task<Void, Error>?
    /// FIFO async lock serializing `.stdio` JSON-RPC request/response pairs against Swift actor reentrancy.
    private var stdioBusy: Bool = false
    private var stdioWaiters: [CheckedContinuation<Void, Never>] = []

    init(config: MCPServerConfig) {
        self.config = config
    }

    deinit {
        try? stdinHandle?.close()
        try? outPipe?.fileHandleForReading.close()
        if let proc = process {
            let pid = proc.processIdentifier
            if pid > 0 {
                _ = Self.activeStdioPIDsLock.withLock { $0.remove(pid) }
            }
            if proc.isRunning {
                proc.terminate()
            }
        }
    }

    private func acquireStdioLock() async {
        if !stdioBusy {
            stdioBusy = true
            return
        }
        await withCheckedContinuation { continuation in
            stdioWaiters.append(continuation)
        }
    }

    private func releaseStdioLock() {
        if !stdioWaiters.isEmpty {
            let next = stdioWaiters.removeFirst()
            next.resume()
        } else {
            stdioBusy = false
        }
    }

    func connectAndListTools() async throws -> [MCPToolDescriptor] {
        try await ensureConnected()

        let listResponse = try await sendJSONRPCRequest(
            method: "tools/list",
            params: [:],
            timeoutSeconds: 15.0
        )

        guard let result = listResponse["result"] as? [String: Any],
              let tools = result["tools"] as? [[String: Any]] else {
            return []
        }

        var descriptors: [MCPToolDescriptor] = []
        descriptors.reserveCapacity(tools.count)

        for rawTool in tools {
            guard let remoteName = rawTool["name"] as? String, !remoteName.isEmpty else { continue }
            let rawDesc = (rawTool["description"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let compactDesc = rawDesc.isEmpty
                ? "MCP tool '\(remoteName)' from \(config.displayName)."
                : (rawDesc.count > 240 ? String(rawDesc.prefix(240)) + "…" : rawDesc)

            let schemaObj = (rawTool["inputSchema"] as? [String: Any]) ?? [
                "type": "object",
                "properties": [String: Any](),
            ]
            let schemaData = (try? JSONSerialization.data(withJSONObject: schemaObj)) ?? Data("{\"type\":\"object\",\"properties\":{}}".utf8)
            let exposedName = Self.makeExposedName(serverID: config.id, remoteName: remoteName)

            descriptors.append(
                MCPToolDescriptor(
                    serverID: config.id,
                    remoteName: remoteName,
                    exposedName: exposedName,
                    description: compactDesc,
                    rawInputSchemaData: schemaData
                )
            )
        }

        return descriptors.sorted { $0.exposedName < $1.exposedName }
    }

    func callTool(remoteName: String, arguments: [String: Any]) async throws -> String {
        try await ensureConnected()

        let response = try await sendJSONRPCRequest(
            method: "tools/call",
            params: [
                "name": remoteName,
                "arguments": arguments,
            ],
            timeoutSeconds: 60.0
        )

        if let errorObj = response["error"] as? [String: Any] {
            let msg = (errorObj["message"] as? String) ?? "Unknown MCP error"
            let code = (errorObj["code"] as? Int) ?? -1
            return "MCP error (\(code)) from \(config.id)/\(remoteName): \(msg)"
        }

        guard let result = response["result"] as? [String: Any] else {
            return "MCP \(config.id)/\(remoteName) returned an empty result."
        }

        let isError = (result["isError"] as? Bool) ?? false
        let contentBlocks = (result["content"] as? [[String: Any]]) ?? []
        var parts: [String] = []

        for block in contentBlocks {
            let type = (block["type"] as? String) ?? "text"
            switch type {
            case "text":
                if let text = block["text"] as? String, !text.isEmpty {
                    parts.append(text)
                }
            case "image":
                let mime = (block["mimeType"] as? String) ?? "image/*"
                let byteCount = (block["data"] as? String)?.count ?? 0
                parts.append("[MCP image content: \(mime), \(byteCount) base64 chars]")
            case "resource":
                if let res = block["resource"] as? [String: Any] {
                    let uri = (res["uri"] as? String) ?? ""
                    let text = (res["text"] as? String) ?? ""
                    parts.append(text.isEmpty ? "[MCP resource: \(uri)]" : "[\(uri)]\n\(text)")
                }
            default:
                if let data = try? JSONSerialization.data(withJSONObject: block),
                   let raw = String(data: data, encoding: .utf8) {
                    parts.append(raw)
                }
            }
        }

        if parts.isEmpty, let structured = result["structuredContent"] {
            if let data = try? JSONSerialization.data(withJSONObject: structured, options: [.prettyPrinted]),
               let text = String(data: data, encoding: .utf8) {
                parts.append(text)
            }
        }

        var combined = parts.joined(separator: "\n")
        if combined.isEmpty {
            combined = isError ? "MCP tool reported an error with no message." : "OK"
        }
        if isError && !combined.lowercased().hasPrefix("error") && !combined.lowercased().hasPrefix("mcp error") {
            combined = "MCP tool error (\(config.id)/\(remoteName)): " + combined
        }
        if combined.count > 24_000 {
            combined = String(combined.prefix(24_000)) + "\n… [MCP output truncated at 24,000 chars]"
        }
        return combined
    }

    func disconnect() {
        connectTask?.cancel()
        connectTask = nil
        isInitialized = false
        httpSessionID = nil
        stdoutBuffer.removeAll(keepingCapacity: false)
        try? stdinHandle?.close()
        try? outPipe?.fileHandleForReading.close()
        stdinHandle = nil
        inPipe = nil
        outPipe = nil
        stdoutFD = -1
        if let proc = process {
            let pid = proc.processIdentifier
            if pid > 0 {
                _ = Self.activeStdioPIDsLock.withLock { $0.remove(pid) }
            }
            if proc.isRunning {
                proc.terminate()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                    if proc.isRunning && pid > 0 {
                        _ = kill(pid, SIGKILL)
                    }
                }
            }
            process = nil
        }
    }

    // MARK: - Handshake & Transport Internals

    private func ensureConnected() async throws {
        if isAlreadyConnected() { return }
        if let existingTask = connectTask {
            try await existingTask.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            try await self.performConnectHandshake()
        }
        connectTask = task
        defer { connectTask = nil }
        try await task.value
    }

    private func isAlreadyConnected() -> Bool {
        switch config.transport {
        case .stdio:
            return process?.isRunning == true && isInitialized
        case .streamableHTTP:
            return isInitialized
        }
    }

    private func performConnectHandshake() async throws {
        switch config.transport {
        case .stdio(let command, let args, let env):
            if let proc = process, proc.isRunning, isInitialized {
                return
            }
            isInitialized = false
            stdoutBuffer.removeAll(keepingCapacity: false)
            try? stdinHandle?.close()
            try? outPipe?.fileHandleForReading.close()
            stdinHandle = nil
            inPipe = nil
            outPipe = nil
            stdoutFD = -1
            if let oldProc = process {
                let oldPID = oldProc.processIdentifier
                if oldPID > 0 {
                    _ = Self.activeStdioPIDsLock.withLock { $0.remove(oldPID) }
                }
                if oldProc.isRunning { oldProc.terminate() }
            }
            process = nil
            try launchStdioProcess(command: command, args: args, extraEnv: env)
        case .streamableHTTP:
            if isInitialized { return }
        }

        _ = try await sendJSONRPCRequest(
            method: "initialize",
            params: [
                "protocolVersion": Self.protocolVersion,
                "capabilities": [String: Any](),
                "clientInfo": [
                    "name": "akash.silicon",
                    "version": "1.0.0",
                ],
            ],
            timeoutSeconds: 12.0
        )
        try await sendJSONRPCNotification(method: "notifications/initialized", params: [:])
        isInitialized = true
    }

    private func launchStdioProcess(command: String, args: [String], extraEnv: [String: String]?) throws {
        let proc = Process()
        let resolvedExec = resolveExecutablePath(command)
        proc.executableURL = URL(fileURLWithPath: resolvedExec)
        proc.arguments = (resolvedExec == "/usr/bin/env") ? ([command] + args) : args

        var mergedEnv = ProcessInfo.processInfo.environment
        if let existingPath = mergedEnv["PATH"] {
            let extras = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
            let missing = extras.filter { !existingPath.contains($0) }
            if !missing.isEmpty {
                mergedEnv["PATH"] = (missing + [existingPath]).joined(separator: ":")
            }
        } else {
            mergedEnv["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        }
        if let extraEnv {
            for (k, v) in extraEnv { mergedEnv[k] = v }
        }
        proc.environment = mergedEnv

        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        try proc.run()
        if proc.processIdentifier > 0 {
            _ = Self.activeStdioPIDsLock.withLock { $0.insert(proc.processIdentifier) }
        }
        // Close parent's unused ends immediately so child exit produces clean EOF
        try? inPipe.fileHandleForReading.close()
        try? outPipe.fileHandleForWriting.close()

        self.process = proc
        self.inPipe = inPipe
        self.outPipe = outPipe
        self.stdinHandle = inPipe.fileHandleForWriting
        self.stdoutFD = outPipe.fileHandleForReading.fileDescriptor
        self.stdoutBuffer.removeAll(keepingCapacity: true)
    }

    private func resolveExecutablePath(_ command: String) -> String {
        if command.hasPrefix("/") { return command }
        let candidates = [
            "/opt/homebrew/bin/\(command)",
            "/usr/local/bin/\(command)",
            "/usr/bin/\(command)",
            "/bin/\(command)",
        ]
        let fm = FileManager.default
        for c in candidates where fm.isExecutableFile(atPath: c) {
            return c
        }
        return "/usr/bin/env"
    }

    private func sendJSONRPCNotification(method: String, params: [String: Any]) async throws {
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "method": method,
            "params": params,
        ]
        switch config.transport {
        case .stdio:
            guard let stdinHandle else { return }
            var data = try JSONSerialization.data(withJSONObject: payload)
            data.append(0x0A) // newline-delimited JSON-RPC per MCP stdio spec
            try stdinHandle.write(contentsOf: data)
        case .streamableHTTP(let urlString, let headers):
            _ = try? await postStreamableHTTP(urlString: urlString, headers: headers, bodyObject: payload, timeoutSeconds: 8.0)
        }
    }

    private func sendJSONRPCRequest(
        method: String,
        params: [String: Any],
        timeoutSeconds: Double
    ) async throws -> [String: Any] {
        switch config.transport {
        case .stdio:
            await acquireStdioLock()
            defer { releaseStdioLock() }

            guard let stdinHandle, stdoutFD >= 0 else {
                throw NSError(domain: "NativeMCP", code: 503, userInfo: [NSLocalizedDescriptionKey: "MCP stdio transport not connected."])
            }
            let reqID = nextRequestID
            nextRequestID += 1
            let payload: [String: Any] = [
                "jsonrpc": "2.0",
                "id": reqID,
                "method": method,
                "params": params,
            ]
            var data = try JSONSerialization.data(withJSONObject: payload)
            data.append(0x0A)
            try stdinHandle.write(contentsOf: data)
            return try await readStdioJSONRPCResponse(expectedID: reqID, timeoutSeconds: timeoutSeconds)

        case .streamableHTTP(let urlString, let headers):
            let reqID = nextRequestID
            nextRequestID += 1
            let payload: [String: Any] = [
                "jsonrpc": "2.0",
                "id": reqID,
                "method": method,
                "params": params,
            ]
            return try await postStreamableHTTP(
                urlString: urlString,
                headers: headers,
                bodyObject: payload,
                timeoutSeconds: timeoutSeconds
            )
        }
    }

    private func readStdioJSONRPCResponse(expectedID: Int, timeoutSeconds: Double) async throws -> [String: Any] {
        let fd = stdoutFD
        let serverID = config.id
        let initialBuffer = stdoutBuffer
        let maxBufferBytes = 16 * 1024 * 1024

        let (result, updatedBuffer): (Result<Data, Error>, Data) = await withCheckedContinuation { continuation in
            CodingWorkspaceEngine.ioQueue.async {
                var buf = initialBuffer
                let deadline = Date().addingTimeInterval(timeoutSeconds)
                var chunk = [UInt8](repeating: 0, count: 8192)

                while Date() < deadline {
                    if buf.count > maxBufferBytes {
                        let overflowErr = NSError(
                            domain: "NativeMCP",
                            code: 413,
                            userInfo: [NSLocalizedDescriptionKey: "MCP stdio buffer exceeded 16 MB limit for \(serverID)."]
                        )
                        continuation.resume(returning: (.failure(overflowErr), Data()))
                        return
                    }
                    while let nlIndex = buf.firstIndex(of: 0x0A) {
                        let lineData = buf[..<nlIndex]
                        buf.removeSubrange(...nlIndex)
                        let trimmed = lineData.drop(while: { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D })
                        guard !trimmed.isEmpty else { continue }
                        let frameData = Data(trimmed)
                        if let obj = try? JSONSerialization.jsonObject(with: frameData) as? [String: Any] {
                            if let respID = obj["id"] as? Int, respID == expectedID {
                                continuation.resume(returning: (.success(frameData), buf))
                                return
                            }
                            if let respIDStr = obj["id"] as? String, Int(respIDStr) == expectedID {
                                continuation.resume(returning: (.success(frameData), buf))
                                return
                            }
                        }
                    }

                    let remMs = Int32(max(10, min(150, deadline.timeIntervalSinceNow * 1000)))
                    var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    let ready = poll(&pfd, 1, remMs)
                    if ready > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                        let n = read(fd, &chunk, chunk.count)
                        if n > 0 {
                            buf.append(contentsOf: chunk[0..<n])
                        } else {
                            break
                        }
                    } else if ready > 0 && (pfd.revents & Int16(POLLHUP | POLLERR)) != 0 {
                        break
                    }
                }

                let timeoutErr = NSError(
                    domain: "NativeMCP",
                    code: 408,
                    userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for MCP stdio response (id=\(expectedID)) from \(serverID)."]
                )
                continuation.resume(returning: (.failure(timeoutErr), buf))
            }
        }

        stdoutBuffer = updatedBuffer
        let frameData = try result.get()
        return (try? JSONSerialization.jsonObject(with: frameData) as? [String: Any]) ?? [:]
    }

    private func postStreamableHTTP(
        urlString: String,
        headers: [String: String]?,
        bodyObject: [String: Any],
        timeoutSeconds: Double
    ) async throws -> [String: Any] {
        guard let url = URL(string: urlString) else {
            throw NSError(domain: "NativeMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid MCP URL: \(urlString)"])
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let httpSessionID, !httpSessionID.isEmpty {
            request.setValue(httpSessionID, forHTTPHeaderField: "Mcp-Session-Id")
        }
        if let headers {
            for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: bodyObject)

        let (data, response) = try await AgentHTTPClient.shortSession.data(for: request)
        if let http = response as? HTTPURLResponse {
            if let sid = http.value(forHTTPHeaderField: "Mcp-Session-Id"), !sid.isEmpty {
                self.httpSessionID = sid
            }
            if !(200...299).contains(http.statusCode) {
                let errText = String(data: data.prefix(512), encoding: .utf8) ?? ""
                throw NSError(
                    domain: "NativeMCP",
                    code: http.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "MCP HTTP \(http.statusCode): \(errText)"]
                )
            }
            let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            if contentType.contains("text/event-stream") {
                return Self.parseFirstJSONRPCFromSSE(data) ?? [:]
            }
        }

        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return obj
        }
        return [:]
    }

    private static func parseFirstJSONRPCFromSSE(_ data: Data) -> [String: Any]? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        var lastMessage: [String: Any]? = nil
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("data:") else { continue }
            let jsonStr = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            guard !jsonStr.isEmpty,
                  let d = jsonStr.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
                continue
            }
            if obj["result"] != nil || obj["error"] != nil {
                return obj
            }
            lastMessage = obj
        }
        return lastMessage
    }

    static func makeExposedName(serverID: String, remoteName: String) -> String {
        let cleanServer = sanitizeIdentifier(serverID)
        let cleanTool = sanitizeIdentifier(remoteName)
        let combined = "mcp__\(cleanServer)__\(cleanTool)"
        return combined.count > 64 ? String(combined.prefix(64)) : combined
    }

    private static func sanitizeIdentifier(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let mapped = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let str = String(mapped).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return str.isEmpty ? "server" : str
    }
}

// MARK: - Global Native MCP Registry (Persisted in Application Support — Zero Repo Pollution)

nonisolated final class NativeMCPRegistry: Sendable {
    static let shared = NativeMCPRegistry()

    private static let logger = Logger(subsystem: "akash.silicon", category: "NativeMCPRegistry")

    private struct State: Sendable {
        var configs: [MCPServerConfig] = []
        var connections: [String: NativeMCPConnection] = [:]
        var descriptorsByExposedName: [String: MCPToolDescriptor] = [:]
        var lastErrorsByServerID: [String: String] = [:]
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    private init() {}

    /// Config path strictly inside `~/Library/Application Support/akash.silicon/mcp-servers.json`.
    static var configFileURL: URL {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("akash.silicon", isDirectory: true)
            .appendingPathComponent("mcp-servers.json")
    }

    /// Returns all currently discovered MCP tools wrapped as `FoundationModels.Tool`.
    func activeDynamicTools() -> [any FoundationModels.Tool] {
        lock.withLock { state in
            state.descriptorsByExposedName.values
                .sorted { $0.exposedName < $1.exposedName }
                .map { DynamicMCPTool(descriptor: $0) }
        }
    }

    /// Returns the raw lossless JSON Schema dictionary for a dynamically registered MCP tool.
    func rawSchema(forToolName name: String) -> [String: Any]? {
        guard let data = lock.withLock({ $0.descriptorsByExposedName[name]?.rawInputSchemaData }) else {
            return nil
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    func savedConfigs() -> [MCPServerConfig] {
        lock.withLock { $0.configs }
    }

    func serverErrors() -> [String: String] {
        lock.withLock { $0.lastErrorsByServerID }
    }

    func connectedServerIDs() -> Set<String> {
        lock.withLock { Set($0.connections.keys) }
    }

    func tools(forServerID serverID: String) -> [MCPToolDescriptor] {
        lock.withLock { state in
            state.descriptorsByExposedName.values
                .filter { $0.serverID == serverID }
                .sorted { $0.exposedName < $1.exposedName }
        }
    }

    /// Toggles an MCP server's enabled state, persists `mcp-servers.json`, and connects/disconnects live.
    func setEnabled(serverID: String, enabled: Bool) async {
        let updatedConfig: MCPServerConfig? = lock.withLock { state in
            guard let idx = state.configs.firstIndex(where: { $0.id == serverID }) else { return nil }
            state.configs[idx].enabled = enabled
            return state.configs[idx]
        }
        persistConfigsLocked()
        guard let cfg = updatedConfig else { return }
        if enabled {
            _ = await connect(config: cfg, persist: true)
        } else {
            await disconnect(serverID: serverID, removeConfig: false)
        }
    }

    /// Loads `mcp-servers.json` from Application Support (if present) and connects all enabled servers in parallel.
    func loadAndConnectEnabledServers() async {
        let url = Self.configFileURL
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let configs = try? JSONDecoder().decode([MCPServerConfig].self, from: data) else {
            return
        }
        lock.withLock { $0.configs = configs }
        await withTaskGroup(of: Void.self) { group in
            for cfg in configs where cfg.enabled {
                group.addTask {
                    _ = await self.connect(config: cfg, persist: false)
                }
            }
        }
    }

    /// Connects (or reconnects) a single MCP server, registers its tools, and optionally persists to `mcp-servers.json`.
    @discardableResult
    func connect(config: MCPServerConfig, persist: Bool = true) async -> Result<[MCPToolDescriptor], Error> {
        let conn = NativeMCPConnection(config: config)
        do {
            let tools = try await conn.connectAndListTools()
            let previous: NativeMCPConnection? = lock.withLock { state in
                let old = state.connections[config.id]
                state.connections[config.id] = conn
                state.lastErrorsByServerID.removeValue(forKey: config.id)
                state.descriptorsByExposedName = state.descriptorsByExposedName.filter { $0.value.serverID != config.id }
                for t in tools {
                    state.descriptorsByExposedName[t.exposedName] = t
                }
                if let idx = state.configs.firstIndex(where: { $0.id == config.id }) {
                    state.configs[idx] = config
                } else {
                    state.configs.append(config)
                }
                return old
            }
            if let previous { await previous.disconnect() }
            if persist { persistConfigsLocked() }
            Self.logger.info("Connected MCP server '\(config.id, privacy: .public)' with \(tools.count) tool(s)")
            return .success(tools)
        } catch {
            await conn.disconnect()
            lock.withLock { state in
                state.lastErrorsByServerID[config.id] = error.localizedDescription
            }
            Self.logger.error("Failed to connect MCP server '\(config.id, privacy: .public)': \(error.localizedDescription, privacy: .public)")
            return .failure(error)
        }
    }

    func disconnect(serverID: String, removeConfig: Bool = false) async {
        let existing: NativeMCPConnection? = lock.withLock { state in
            state.descriptorsByExposedName = state.descriptorsByExposedName.filter { $0.value.serverID != serverID }
            state.lastErrorsByServerID.removeValue(forKey: serverID)
            if removeConfig {
                state.configs.removeAll { $0.id == serverID }
            }
            return state.connections.removeValue(forKey: serverID)
        }
        if let existing { await existing.disconnect() }
        if removeConfig { persistConfigsLocked() }
    }

    func callTool(serverID: String, remoteToolName: String, arguments: [String: Any]) async -> String {
        guard let conn = lock.withLock({ $0.connections[serverID] }) else {
            return "MCP error: server '\(serverID)' is not connected."
        }
        do {
            return try await conn.callTool(remoteName: remoteToolName, arguments: arguments)
        } catch {
            return "MCP error calling \(serverID)/\(remoteToolName): \(error.localizedDescription)"
        }
    }

    private func persistConfigsLocked() {
        let configs = lock.withLock { $0.configs }
        let url = Self.configFileURL
        let dir = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(configs) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
