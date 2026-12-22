//
//  AgentTools.swift
//  agent
//

import AppKit
import Foundation
import FoundationModels
import os
import SwiftData

// MARK: - Active Model Route Bridge (Allows Parallel Subagents to Inherit the Thread's Active Model)

nonisolated final class ActiveRouteBridge: Sendable {
    static let shared = ActiveRouteBridge()

    private let lock = OSAllocatedUnfairLock<ActiveModelRoute>(initialState: .onDevice)

    private init() {}

    var currentRoute: ActiveModelRoute {
        lock.withLock { $0 }
    }

    func setActiveRoute(_ route: ActiveModelRoute) {
        lock.withLock { $0 = route }
    }
}

// MARK: - Approval Bridge (Only for External / Sensitive Actions)

/// Coordinates user approval ONLY for sensitive/mutating tool actions (e.g. opening an external URL).
/// All read-only tools (`get_current_datetime`, `search_web`, `fetch_webpage`, `calculate`,
/// `search_conversations`) run autonomously with zero interruptions.
final class AgentToolApprovalBridge {
    static let shared = AgentToolApprovalBridge()

    private weak var runtime: AgentRuntime?

    private init() {}

    func configure(runtime: AgentRuntime) {
        self.runtime = runtime
    }

    func requestApproval(toolName: String, detail: String) async -> Bool {
        guard let runtime else { return false }
        final class ResolveState { var didResume = false }
        let state = ResolveState()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                runtime.pendingApproval = PendingToolApproval(
                    toolName: toolName,
                    detail: detail
                ) { [weak runtime] allowed in
                    guard !state.didResume else { return }
                    state.didResume = true
                    runtime?.pendingApproval = nil
                    continuation.resume(returning: allowed)
                }
            }
        } onCancel: {
            Task { @MainActor [weak runtime] in
                runtime?.pendingApproval?.resolve(false)
            }
        }
    }
}

// MARK: - Tool Registry & JSON Schema Export
// PERMANENT ARCHITECTURE RULES (NEVER VIOLATE):
// 1. ZERO-POLLUTION: NEVER add tools or loaders that inject CLAUDE.md, AGENTS.md, .agent/, or
//    hidden index/rule files into user repositories. Keep all code intelligence 100% live.
// 2. NO WORKSPACE-AWARE TOOL PRUNING: Workspace-Aware Dynamic Tool Pruning (`generalTools` /
//    `hasWorkspace` gating) was intentionally REMOVED because it went directly against our
//    mindset — hiding coding tools when no folder is attached cripples agent autonomy (making
//    the model say "I can't see code changes") AND busts KV-cache prefix stability whenever a
//    folder is attached/detached. Always expose the full, constant, alphabetically sorted toolset
//    (including any dynamically connected MCP tools) while maintaining 0 system prompt tokens.

nonisolated enum AgentToolRegistry {
    /// Full, constant, deterministically sorted toolset (built-ins + active MCP tools) for
    /// 100% KV-cache prefix stability across turns and unrestricted autonomy with 0 system prompt.
    static var defaultTools: [any FoundationModels.Tool] {
        let builtIn: [any FoundationModels.Tool] = [
            ApplyPatchTool(),
            CalculateTool(),
            DataflowSliceTool(),
            EditFileTool(),
            FetchWebpageTool(),
            FindFilesTool(),
            GetCurrentDateTimeTool(),
            GitInspectTool(),
            LSPQueryTool(),
            OpenURLTool(),
            ProjectDiagnosticsTool(),
            RaceInShadowTool(),
            RankContextTool(),
            ReadFileTool(),
            ReadProcessOutputTool(),
            ReadSkeletonTool(),
            ReadTerminalBufferTool(),
            RelatedFilesTool(),
            RepoMapTool(),
            RunShellTool(),
            SearchCodeTool(),
            SearchConversationsTool(),
            SearchWebTool(),
            SpawnSubagentTool(),
            StartProcessTool(),
            StopProcessTool(),
            VerifyInShadowTool(),
        ]
        let mcpTools = NativeMCPRegistry.shared.activeDynamicTools()
        guard !mcpTools.isEmpty else { return builtIn }
        return (builtIn + mcpTools).sorted { $0.name < $1.name }
    }

    /// Compact toolset strictly for Apple's 4,096-token On-Device `SystemLanguageModel.default`.
    /// Serializing all 27 coding tools alone consumes ~4,050 tokens and immediately overflows
    /// Apple's hard 4K context ceiling; cloud/external/PCC routes always receive full `defaultTools`.
    static var onDeviceTools: [any FoundationModels.Tool] {
        [
            CalculateTool(),
            GetCurrentDateTimeTool(),
            SearchConversationsTool(),
        ]
    }

    /// Read-only isolated toolset for parallel subagents (strictly depth 1 — cannot spawn nested subagents).
    static var readOnlySubagentTools: [any FoundationModels.Tool] {
        [
            CalculateTool(),
            DataflowSliceTool(),
            FetchWebpageTool(),
            FindFilesTool(),
            GetCurrentDateTimeTool(),
            GitInspectTool(),
            LSPQueryTool(),
            ProjectDiagnosticsTool(),
            RankContextTool(),
            ReadFileTool(),
            ReadSkeletonTool(),
            RelatedFilesTool(),
            RepoMapTool(),
            SearchCodeTool(),
            SearchWebTool(),
        ]
    }

    static func symbolName(for toolName: String) -> String {
        switch toolName {
        case "repo_map": return "folder.badge.gearshape"
        case "find_files": return "doc.text.magnifyingglass"
        case "rank_context": return "point.3.filled.connected.trianglepath.dotted"
        case "read_file": return "doc.text"
        case "read_skeleton": return "list.bullet.indent"
        case "related_files": return "point.3.connected.trianglepath.dotted"
        case "dataflow_slice": return "arrow.triangle.branch"
        case "lsp_query": return "curlybraces.square"
        case "git_inspect": return "arrow.triangle.branch"
        case "project_diagnostics": return "stethoscope"
        case "start_process": return "play.circle"
        case "read_process_output": return "text.alignleft"
        case "stop_process": return "stop.circle"
        case "search_code": return "magnifyingglass"
        case "edit_file": return "pencil.and.outline"
        case "apply_patch": return "doc.badge.plus"
        case "verify_in_shadow": return "checkmark.shield"
        case "race_in_shadow": return "flag.checkered.2.crossed"
        case "read_terminal_buffer": return "apple.terminal"
        case "run_shell": return "terminal"
        case "spawn_subagent": return "sparkles.rectangle.stack"
        case "get_current_datetime": return "clock"
        case "search_web": return "magnifyingglass"
        case "fetch_webpage": return "globe"
        case "calculate": return "function"
        case "search_conversations": return "bubble.left.and.text.bubble.right"
        case "open_url": return "arrow.up.right.square"
        default: return "wrench.and.screwdriver"
        }
    }

    static func displayTitle(for toolName: String, argumentsJSON: String? = nil) -> String {
        let args = parseArguments(argumentsJSON)
        switch toolName {
        case "repo_map":
            if let p = stringArg(args, keys: ["path"]) {
                return "Mapped \(compactFilename(p))"
            }
            return "Mapped workspace"
        case "find_files":
            if let pat = stringArg(args, keys: ["pattern"]) {
                return "Found files matching \(quoted(pat))"
            }
            return "Found files"
        case "read_file":
            if let p = stringArg(args, keys: ["path"]) {
                return "Read \(compactFilename(p))"
            }
            return "Read file"
        case "read_skeleton":
            if let p = stringArg(args, keys: ["path"]) {
                return "Skeletonized \(compactFilename(p))"
            }
            return "Read code skeleton"
        case "related_files":
            if let p = stringArg(args, keys: ["path"]) {
                return "Checked co-change files for \(compactFilename(p))"
            }
            return "Checked git co-change coupling"
        case "dataflow_slice":
            if let v = stringArg(args, keys: ["variable"]), let p = stringArg(args, keys: ["path"]) {
                return "Sliced \(v) in \(compactFilename(p))"
            }
            return "Computed dataflow slice"
        case "lsp_query":
            if let op = stringArg(args, keys: ["operation"]), let p = stringArg(args, keys: ["path"]) {
                return "LSP \(op) in \(compactFilename(p))"
            }
            return "Queried language server"
        case "search_code":
            if let q = stringArg(args, keys: ["query"]) {
                return "Searched code for \(quoted(q))"
            }
            return "Searched code"
        case "edit_file":
            if let p = stringArg(args, keys: ["path"]) {
                return "Edited \(compactFilename(p))"
            }
            return "Edited file"
        case "apply_patch":
            return "Applied multi-file patch"
        case "rank_context":
            if let q = stringArg(args, keys: ["query"]) {
                return "Ranked context for \(quoted(q))"
            }
            return "Ranked codebase context (PPR)"
        case "verify_in_shadow":
            if let cmd = stringArg(args, keys: ["verify_command"]) {
                return "Shadow-verified via \(truncated(cmd, max: 36))"
            }
            return "Verified patch in APFS shadow"
        case "race_in_shadow":
            if let cmd = stringArg(args, keys: ["verify_command"]) {
                return "Raced patches via \(truncated(cmd, max: 36))"
            }
            return "Raced candidate patches in APFS shadows"
        case "git_inspect":
            if let op = stringArg(args, keys: ["operation"]) {
                return "Inspected git \(op)"
            }
            return "Inspected git repository"
        case "project_diagnostics":
            return "Ran project diagnostics"
        case "start_process":
            if let cmd = stringArg(args, keys: ["command"]) {
                return "Started \(truncated(cmd, max: 38))"
            }
            return "Started background process"
        case "read_process_output":
            if let id = stringArg(args, keys: ["process_id"]) {
                return "Read output of \(id)"
            }
            return "Read background process output"
        case "stop_process":
            if let id = stringArg(args, keys: ["process_id"]) {
                return "Stopped \(id)"
            }
            return "Stopped background process"
        case "read_terminal_buffer":
            return "Read live ⌘J terminal output"
        case "spawn_subagent":
            if let t = stringArg(args, keys: ["task"]) {
                return "Subagent: \(truncated(t, max: 42))"
            }
            return "Completed subagent task"
        case "run_shell":
            if let cmd = stringArg(args, keys: ["command"]) {
                return "Ran \(truncated(cmd, max: 44))"
            }
            return "Ran shell command"
        case "get_current_datetime":
            return "Checked date & time"
        case "search_web":
            if let q = stringArg(args, keys: ["query", "q"]) {
                return "Searched the web for \(quoted(q))"
            }
            return "Searched the web"
        case "fetch_webpage":
            if let url = stringArg(args, keys: ["url"]) {
                return "Read \(compactHost(url))"
            }
            return "Read webpage"
        case "calculate":
            if let expr = stringArg(args, keys: ["expression"]) {
                return "Calculated \(truncated(expr, max: 44))"
            }
            return "Calculated expression"
        case "search_conversations":
            if let q = stringArg(args, keys: ["query", "q"]) {
                return "Searched past chats for \(quoted(q))"
            }
            return "Searched past chats"
        case "open_url":
            if let url = stringArg(args, keys: ["url"]) {
                return "Opened \(compactHost(url))"
            }
            return "Opened URL"
        default:
            return toolName
        }
    }

    static func runningStatus(for toolName: String, argumentsJSON: String? = nil) -> String {
        let args = parseArguments(argumentsJSON)
        switch toolName {
        case "repo_map":
            if let p = stringArg(args, keys: ["path"]) {
                return "Mapping \(compactFilename(p))"
            }
            return "Mapping workspace"
        case "find_files":
            if let pat = stringArg(args, keys: ["pattern"]) {
                return "Finding files matching \(quoted(pat))"
            }
            return "Finding files"
        case "read_file":
            if let p = stringArg(args, keys: ["path"]) {
                return "Reading \(compactFilename(p))"
            }
            return "Reading file"
        case "read_skeleton":
            if let p = stringArg(args, keys: ["path"]) {
                return "Skeletonizing \(compactFilename(p))"
            }
            return "Reading code skeleton"
        case "related_files":
            if let p = stringArg(args, keys: ["path"]) {
                return "Tracing git co-changes for \(compactFilename(p))"
            }
            return "Tracing git co-change coupling"
        case "dataflow_slice":
            if let v = stringArg(args, keys: ["variable"]) {
                return "Slicing dataflow for \(v)"
            }
            return "Computing dataflow slice"
        case "lsp_query":
            if let op = stringArg(args, keys: ["operation"]), let p = stringArg(args, keys: ["path"]) {
                return "Querying LSP \(op) in \(compactFilename(p))"
            }
            return "Querying language server"
        case "search_code":
            if let q = stringArg(args, keys: ["query"]) {
                return "Searching code for \(quoted(q))"
            }
            return "Searching code"
        case "edit_file":
            if let p = stringArg(args, keys: ["path"]) {
                return "Editing \(compactFilename(p))"
            }
            return "Editing file"
        case "apply_patch":
            return "Applying multi-file patch"
        case "rank_context":
            if let q = stringArg(args, keys: ["query"]) {
                return "Ranking PPR context for \(quoted(q))"
            }
            return "Ranking codebase context (PPR)"
        case "verify_in_shadow":
            if let cmd = stringArg(args, keys: ["verify_command"]) {
                return "Cloning APFS shadow & running \(truncated(cmd, max: 32))"
            }
            return "Verifying patch in APFS shadow clone"
        case "race_in_shadow":
            if let cmd = stringArg(args, keys: ["verify_command"]) {
                return "Racing APFS shadows via \(truncated(cmd, max: 32))"
            }
            return "Racing candidate patches in parallel shadows"
        case "git_inspect":
            if let op = stringArg(args, keys: ["operation"]) {
                return "Running git \(op)"
            }
            return "Inspecting git repository"
        case "project_diagnostics":
            return "Running project diagnostics"
        case "start_process":
            if let cmd = stringArg(args, keys: ["command"]) {
                return "Starting \(truncated(cmd, max: 38))"
            }
            return "Starting background process"
        case "read_process_output":
            if let id = stringArg(args, keys: ["process_id"]) {
                return "Reading output of \(id)"
            }
            return "Reading background process output"
        case "stop_process":
            if let id = stringArg(args, keys: ["process_id"]) {
                return "Stopping \(id)"
            }
            return "Stopping background process"
        case "read_terminal_buffer":
            return "Reading ⌘J terminal buffer"
        case "spawn_subagent":
            if let t = stringArg(args, keys: ["task"]) {
                return "Subagent researching \(truncated(t, max: 36))"
            }
            return "Running parallel subagent"
        case "run_shell":
            if let cmd = stringArg(args, keys: ["command"]) {
                return "Running \(truncated(cmd, max: 40))"
            }
            return "Running shell command"
        case "get_current_datetime":
            return "Checking date & time"
        case "search_web":
            if let q = stringArg(args, keys: ["query", "q"]) {
                return "Searching the web for \(quoted(q))"
            }
            return "Searching the web"
        case "fetch_webpage":
            if let url = stringArg(args, keys: ["url"]) {
                return "Reading \(compactHost(url))"
            }
            return "Reading webpage"
        case "calculate":
            if let expr = stringArg(args, keys: ["expression"]) {
                return "Calculating \(truncated(expr, max: 44))"
            }
            return "Calculating"
        case "search_conversations":
            if let q = stringArg(args, keys: ["query", "q"]) {
                return "Searching past chats for \(quoted(q))"
            }
            return "Searching conversations"
        case "open_url":
            if let url = stringArg(args, keys: ["url"]) {
                return "Requesting approval for \(compactHost(url))"
            }
            return "Requesting approval to open URL"
        default:
            return "Running \(toolName)"
        }
    }

    private static func compactFilename(_ rawPath: String) -> String {
        let cleaned = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (cleaned as NSString).lastPathComponent
        return name.isEmpty ? truncated(cleaned, max: 36) : truncated(name, max: 36)
    }

    private static func parseArguments(_ raw: String?) -> [String: Any] {
        guard let raw, let data = raw.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return dict
    }

    private static func stringArg(_ dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let val = dict[key] as? String {
                let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    private static func quoted(_ text: String, max: Int = 46) -> String {
        "\"\(truncated(text, max: max))\""
    }

    private static func truncated(_ text: String, max: Int) -> String {
        text.count > max ? String(text.prefix(max)) + "…" : text
    }

    private static func compactHost(_ rawURL: String) -> String {
        if let url = URL(string: rawURL), let host = url.host {
            let cleanHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            return cleanHost
        }
        return truncated(rawURL, max: 40)
    }

    /// Converts a macOS 27 `Transcript.ToolDefinition` into a clean JSON Schema Draft 7 dictionary
    /// compatible with OpenAI, Vercel AI Gateway, OpenRouter, Anthropic, and Gemini function calling.
    /// Preserves raw lossless JSON Schemas for dynamically bridged MCP tools.
    static func parametersJSONObject(for definition: Transcript.ToolDefinition) -> [String: Any] {
        if let rawMCPSchema = NativeMCPRegistry.shared.rawSchema(forToolName: definition.name) {
            var schema = sanitizeJSONSchema(rawMCPSchema)
            if schema["type"] == nil { schema["type"] = "object" }
            if schema["properties"] == nil { schema["properties"] = [String: Any]() }
            return schema
        }
        if let data = try? JSONEncoder().encode(definition.parameters),
           let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            var schema = sanitizeJSONSchema(raw)
            if schema["type"] == nil {
                schema["type"] = "object"
            }
            if schema["properties"] == nil {
                schema["properties"] = [String: Any]()
            }
            return schema
        }
        return [
            "type": "object",
            "properties": [String: Any](),
        ]
    }

    private static func sanitizeJSONSchema(_ dict: [String: Any]) -> [String: Any] {
        var clean: [String: Any] = [:]
        for (key, value) in dict {
            // Strip Apple FoundationModels-proprietary keys rejected by strict OpenAI/Gemini gateways
            if key == "x-order" || key == "title" { continue }
            if let nested = value as? [String: Any] {
                clean[key] = sanitizeJSONSchema(nested)
            } else if let array = value as? [[String: Any]] {
                clean[key] = array.map { sanitizeJSONSchema($0) }
            } else {
                clean[key] = value
            }
        }
        return clean
    }
}

// MARK: - 1. Autonomous: Current Date & Time

nonisolated struct GetCurrentDateTimeTool: FoundationModels.Tool {
    let name = "get_current_datetime"
    let description = "Returns the user's current local date, time, weekday, and timezone."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "GetCurrentDateTimeArguments",
            description: "No arguments required.",
            properties: []
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let now = Date()
        let formatted = now.formatted(date: .complete, time: .complete)
        let tz = TimeZone.current.identifier
        return "\(formatted) (Timezone: \(tz))"
    }
}

// MARK: - 2. Autonomous: Web Search (DuckDuckGo HTML)

nonisolated struct SearchWebTool: FoundationModels.Tool {
    let name = "search_web"
    let description = "Searches the web for up-to-date information and returns top titles, URLs, and snippets."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "SearchWebArguments",
            description: "Web search query parameters.",
            properties: [
                .init(
                    name: "query",
                    description: "Search query string.",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let query = (try? arguments.value(String.self, forProperty: "query"))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !query.isEmpty else { return "Error: query cannot be empty." }

        // Primary: DuckDuckGo HTML (detecting HTTP 202 anomaly bot walls instead of masking them as empty)
        var wasBotChallenged = false
        if let html = await Self.fetchDDGEndpoint(base: "https://html.duckduckgo.com/html/", query: query, botFlag: &wasBotChallenged) {
            let results = Self.parseDuckDuckGoResults(from: html, limit: 6)
            if !results.isEmpty {
                return results.enumerated().map { idx, item in
                    "\(idx + 1). \(item.title)\n   URL: \(item.url)\n   \(item.snippet)"
                }.joined(separator: "\n\n")
            }
        }

        // Fallback: DuckDuckGo Lite endpoint
        var liteChallenged = false
        if let liteHTML = await Self.fetchDDGEndpoint(base: "https://lite.duckduckgo.com/lite/", query: query, botFlag: &liteChallenged) {
            let liteResults = Self.parseDuckDuckGoLiteResults(from: liteHTML, limit: 6)
            if !liteResults.isEmpty {
                return liteResults.enumerated().map { idx, item in
                    "\(idx + 1). \(item.title)\n   URL: \(item.url)\n   \(item.snippet)"
                }.joined(separator: "\n\n")
            }
        }

        // Actionable guidance so the model adapts immediately instead of retrying the same blocked query
        var hint = wasBotChallenged || liteChallenged
            ? "Web search engine rate-limited or bot-challenged this query (HTTP 202 anomaly challenge)."
            : "No web search results for \"\(query)\"."
        if let rawGitHubHint = Self.extractDirectGitHubRawHint(from: query) {
            hint += "\nDirect raw GitHub URL detected — call fetch_webpage on: \(rawGitHubHint)"
        } else {
            hint += "\nActionable alternatives: simplify the query without site: operators, call fetch_webpage directly on known docs/GitHub URLs, or inspect local dependencies/docs via run_shell."
        }
        return hint
    }

    private static func fetchDDGEndpoint(base: String, query: String, botFlag: inout Bool) async -> String? {
        guard var components = URLComponents(string: base) else { return nil }
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        guard let url = components.url else { return nil }

        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_0) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

        guard let (data, response) = try? await AgentHTTPClient.shortSession.data(for: request),
              let html = String(data: data, encoding: .utf8) else {
            return nil
        }
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 200
        if statusCode == 202 || statusCode == 403 || statusCode == 429
            || html.contains("anomaly.js") || html.contains("anomaly-modal") || html.contains("challenge-form") {
            botFlag = true
            return nil
        }
        return html
    }

    private static let liteLinkRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"<a[^>]*class=\"result-link\"[^>]*href=\"([^\"]+)\"[^>]*>([\\s\\S]*?)</a>"#,
        options: [.caseInsensitive]
    )

    private static func parseDuckDuckGoLiteResults(from html: String, limit: Int) -> [SearchHit] {
        guard let regex = Self.liteLinkRegex else { return [] }
        let nsHTML = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: nsHTML.length))
        return matches.prefix(limit).compactMap { match in
            let href = Self.resolveDDGRedirect(nsHTML.substring(with: match.range(at: 1)))
            let title = HTMLTextExtractor.stripHTML(nsHTML.substring(with: match.range(at: 2)))
            return title.isEmpty ? nil : SearchHit(title: title, url: href, snippet: "")
        }
    }

    private static func extractDirectGitHubRawHint(from query: String) -> String? {
        let tokens = query.split(whereSeparator: \.isWhitespace).map(String.init)
        for token in tokens {
            let cleaned = token.hasPrefix("site:") ? String(token.dropFirst(5)) : token
            let normalized = cleaned.hasPrefix("http") ? cleaned : "https://" + cleaned
            if let raw = FetchWebpageTool.rewriteGitHubBlobToRaw(normalized), raw != normalized {
                return raw
            }
        }
        return nil
    }

    private struct SearchHit {
        let title: String
        let url: String
        let snippet: String
    }

    private static let linkRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"<a[^>]*class="result__a"[^>]*href="([^"]+)"[^>]*>([\s\S]*?)</a>"#,
        options: [.caseInsensitive]
    )

    private static let snippetRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"<a[^>]*class="result__snippet"[^>]*>([\s\S]*?)</a>|<div[^>]*class="result__snippet"[^>]*>([\s\S]*?)</div>"#,
        options: [.caseInsensitive]
    )

    private static func parseDuckDuckGoResults(from html: String, limit: Int) -> [SearchHit] {
        var hits: [SearchHit] = []
        guard let linkRegex = Self.linkRegex,
              let snippetRegex = Self.snippetRegex else {
            return []
        }

        let nsHTML = html as NSString
        let fullRange = NSRange(location: 0, length: nsHTML.length)
        let linkMatches = linkRegex.matches(in: html, range: fullRange)
        let snippetMatches = snippetRegex.matches(in: html, range: fullRange)

        for (index, match) in linkMatches.prefix(limit).enumerated() {
            let rawHref = nsHTML.substring(with: match.range(at: 1))
            let rawTitle = nsHTML.substring(with: match.range(at: 2))
            let cleanTitle = HTMLTextExtractor.stripHTML(rawTitle)
            let resolvedURL = Self.resolveDDGRedirect(rawHref)

            var snippet = ""
            if index < snippetMatches.count {
                let sMatch = snippetMatches[index]
                let r1 = sMatch.range(at: 1)
                let r2 = sMatch.range(at: 2)
                if r1.location != NSNotFound {
                    snippet = HTMLTextExtractor.stripHTML(nsHTML.substring(with: r1))
                } else if r2.location != NSNotFound {
                    snippet = HTMLTextExtractor.stripHTML(nsHTML.substring(with: r2))
                }
            }

            if !cleanTitle.isEmpty {
                hits.append(SearchHit(title: cleanTitle, url: resolvedURL, snippet: snippet))
            }
        }
        return hits
    }

    private static func resolveDDGRedirect(_ href: String) -> String {
        let unescaped = href.replacingOccurrences(of: "&amp;", with: "&")
        if let components = URLComponents(string: unescaped.hasPrefix("//") ? "https:" + unescaped : unescaped),
           let uddg = components.queryItems?.first(where: { $0.name == "uddg" })?.value {
            return uddg
        }
        return unescaped
    }
}

// MARK: - 3. Autonomous: Fetch Webpage

nonisolated struct FetchWebpageTool: FoundationModels.Tool {
    let name = "fetch_webpage"
    let description = "Fetches a public http/https webpage and extracts its readable text content."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "FetchWebpageArguments",
            description: "Webpage fetch parameters.",
            properties: [
                .init(
                    name: "url",
                    description: "Full https:// or http:// URL to read.",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    /// Rewrites `https://github.com/<owner>/<repo>/blob/<branch>/<path>` to `raw.githubusercontent.com`
    /// so GitHub documentation/source fetches return clean Markdown/code instead of HTML chrome.
    static func rewriteGitHubBlobToRaw(_ rawURL: String) -> String? {
        guard let url = URL(string: rawURL),
              let host = url.host?.lowercased(),
              host == "github.com" || host == "www.github.com" else {
            return rawURL
        }
        let comps = url.pathComponents.filter { $0 != "/" }
        guard comps.count >= 5, comps[2] == "blob" else { return rawURL }
        let owner = comps[0]
        let repo = comps[1]
        let branch = comps[3]
        let rest = comps.dropFirst(4).joined(separator: "/")
        return "https://raw.githubusercontent.com/\(owner)/\(repo)/\(branch)/\(rest)"
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let raw = (try? arguments.value(String.self, forProperty: "url"))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let targetRaw = Self.rewriteGitHubBlobToRaw(raw) ?? raw
        guard let url = URL(string: targetRaw),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            return "Error: provide a valid http:// or https:// URL."
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("text/markdown, text/plain;q=0.9, text/html;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_0) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )

        let (data, response) = try await AgentHTTPClient.shortSession.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            return "Error: HTTP \(http.statusCode) while fetching \(targetRaw)."
        }

        let body = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        let contentType = ((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if contentType.contains("text/plain") || contentType.contains("text/markdown") || targetRaw.contains("raw.githubusercontent.com") {
            let maxChars = 24_000
            if body.count > maxChars {
                return String(body.prefix(maxChars)) + "\n\n[Truncated after \(maxChars) characters]"
            }
            return body.isEmpty ? "The page returned no readable text." : body
        }

        let text = HTMLTextExtractor.extractReadableText(from: body, maxChars: 16_000)
        return text.isEmpty ? "The page returned no readable text." : text
    }
}

// MARK: - 4. Autonomous: Math Calculator

nonisolated struct CalculateTool: FoundationModels.Tool {
    let name = "calculate"
    let description = "Evaluates a numeric arithmetic expression accurately (supports +, -, *, /, parentheses, decimals)."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "CalculateArguments",
            description: "Math expression parameters.",
            properties: [
                .init(
                    name: "expression",
                    description: "Arithmetic expression, e.g. '(1450 * 0.18) + 250'.",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let raw = (try? arguments.value(String.self, forProperty: "expression"))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !raw.isEmpty else { return "Error: expression cannot be empty." }

        guard let value = Self.evaluate(raw), value.isFinite else {
            return "Error: invalid arithmetic expression. Use balanced parentheses, numbers, and + - * /."
        }
        return "\(raw) = \(value)"
    }

    /// Crash-safe pure-Swift recursive-descent evaluator (replaces NSExpression which throws
    /// uncaught Objective-C NSInvalidArgumentException on malformed syntax like `1 + * 2`).
    private static func evaluate(_ input: String) -> Double? {
        var parser = ArithmeticParser(input)
        guard let value = parser.parseExpression() else { return nil }
        parser.skipWhitespace()
        return parser.isAtEnd ? value : nil
    }

    private struct ArithmeticParser {
        private let chars: [Character]
        private var index: Int = 0

        init(_ input: String) {
            self.chars = Array(input)
        }

        var isAtEnd: Bool { index >= chars.count }

        mutating func skipWhitespace() {
            while index < chars.count, chars[index].isWhitespace {
                index += 1
            }
        }

        mutating func parseExpression() -> Double? {
            guard var lhs = parseTerm() else { return nil }
            while true {
                skipWhitespace()
                guard index < chars.count else { break }
                let op = chars[index]
                guard op == "+" || op == "-" else { break }
                index += 1
                guard let rhs = parseTerm() else { return nil }
                lhs = (op == "+") ? (lhs + rhs) : (lhs - rhs)
            }
            return lhs
        }

        mutating func parseTerm() -> Double? {
            guard var lhs = parseUnary() else { return nil }
            while true {
                skipWhitespace()
                guard index < chars.count else { break }
                let op = chars[index]
                guard op == "*" || op == "/" else { break }
                index += 1
                guard let rhs = parseUnary() else { return nil }
                if op == "/" {
                    guard rhs != 0 else { return nil }
                    lhs /= rhs
                } else {
                    lhs *= rhs
                }
            }
            return lhs
        }

        mutating func parseUnary() -> Double? {
            skipWhitespace()
            guard index < chars.count else { return nil }
            if chars[index] == "+" {
                index += 1
                return parseUnary()
            }
            if chars[index] == "-" {
                index += 1
                guard let val = parseUnary() else { return nil }
                return -val
            }
            return parsePrimary()
        }

        mutating func parsePrimary() -> Double? {
            skipWhitespace()
            guard index < chars.count else { return nil }
            if chars[index] == "(" {
                index += 1
                guard let inner = parseExpression() else { return nil }
                skipWhitespace()
                guard index < chars.count, chars[index] == ")" else { return nil }
                index += 1
                return inner
            }
            let start = index
            var sawDot = false
            var sawDigit = false
            while index < chars.count {
                let ch = chars[index]
                if ch.isNumber {
                    sawDigit = true
                    index += 1
                } else if ch == "." && !sawDot {
                    sawDot = true
                    index += 1
                } else {
                    break
                }
            }
            guard sawDigit else { return nil }
            return Double(String(chars[start..<index]))
        }
    }
}

// MARK: - 5. Autonomous: Search Local Conversations

nonisolated struct SearchConversationsTool: FoundationModels.Tool {
    let name = "search_conversations"
    let description = "Searches the user's past local conversations in Agent by keyword."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "SearchConversationsArguments",
            description: "Conversation search parameters.",
            properties: [
                .init(
                    name: "query",
                    description: "Keyword or topic to search in past conversations.",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let query = (try? arguments.value(String.self, forProperty: "query"))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !query.isEmpty else { return "Error: query cannot be empty." }

        return await MainActor.run {
            guard let container = AgentAppBridge.shared.modelContainer else {
                return "Conversation store is unavailable."
            }
            let context = ModelContext(container)
            var descriptor = FetchDescriptor<AgentThread>(
                sortBy: [SortDescriptor(\AgentThread.updatedAt, order: .reverse)]
            )
            descriptor.fetchLimit = 50
            guard let threads = try? context.fetch(descriptor) else {
                return "No past conversations matched \"\(query)\"."
            }
            let matches = threads.filter { thread in
                guard !thread.messages.isEmpty else { return false }
                return thread.title.localizedCaseInsensitiveContains(query) ||
                    thread.messages.contains { $0.content.localizedCaseInsensitiveContains(query) }
            }
            if matches.isEmpty {
                return "No past conversations matched \"\(query)\"."
            }
            return matches.prefix(6).map { thread in
                let snippet = thread.sortedMessages
                    .first(where: { $0.content.localizedCaseInsensitiveContains(query) })?.content
                    ?? thread.sortedMessages.last?.content
                    ?? ""
                let compact = snippet.replacingOccurrences(of: "\n", with: " ").prefix(160)
                return "- \(thread.title): \(compact)"
            }.joined(separator: "\n")
        }
    }
}

// MARK: - Native Direct-Access Coding Tools (Zero Permission Popups, Off-MainActor)

nonisolated struct RepoMapTool: FoundationModels.Tool {
    let name = "repo_map"
    let description = "Directory tree + top-level symbols for a folder/file. Use for structural overview; prefer rank_context for task-specific file discovery."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "RepoMapArguments",
            description: "Repository map options.",
            properties: [
                .init(
                    name: "path",
                    description: "Optional relative or absolute folder/file path (defaults to active workspace).",
                    schema: DynamicGenerationSchema(type: String.self),
                    isOptional: true
                ),
                .init(
                    name: "max_files",
                    description: "Maximum files to include (default 80, max 200).",
                    schema: DynamicGenerationSchema(type: Int.self),
                    isOptional: true
                ),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let path = try? arguments.value(String.self, forProperty: "path")
        let maxFiles = (try? arguments.value(Int.self, forProperty: "max_files")) ?? 80
        return await CodingWorkspaceEngine.runOffCooperativePool {
            CodingWorkspaceEngine.shared.repoMap(path: path, maxFiles: maxFiles)
        }
    }
}

nonisolated struct FindFilesTool: FoundationModels.Tool {
    let name = "find_files"
    let description = "Fast glob/name file finder (respects .gitignore). Use when you know a filename pattern."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "FindFilesArguments",
            description: "File glob search parameters.",
            properties: [
                .init(
                    name: "pattern",
                    description: "Filename substring or glob pattern (e.g. '*.kt', '*Payments*', 'src/**/*.ts').",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
                .init(
                    name: "path",
                    description: "Optional folder path (defaults to active workspace).",
                    schema: DynamicGenerationSchema(type: String.self),
                    isOptional: true
                ),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let pattern = (try? arguments.value(String.self, forProperty: "pattern")) ?? "*"
        let path = try? arguments.value(String.self, forProperty: "path")
        return await CodingWorkspaceEngine.runOffCooperativePool {
            CodingWorkspaceEngine.shared.findFiles(pattern: pattern, path: path)
        }
    }
}

nonisolated struct ReadFileTool: FoundationModels.Tool {
    let name = "read_file"
    let description = "Reads exact hash-anchored lines (default 1-250). Prefer read_skeleton first on large files (>350 lines)."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "ReadFileArguments",
            description: "File read parameters.",
            properties: [
                .init(
                    name: "path",
                    description: "Relative or absolute path to the file.",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
                .init(
                    name: "start_line",
                    description: "Optional 1-indexed start line (default 1).",
                    schema: DynamicGenerationSchema(type: Int.self),
                    isOptional: true
                ),
                .init(
                    name: "end_line",
                    description: "Optional 1-indexed inclusive end line (max 400 lines per call).",
                    schema: DynamicGenerationSchema(type: Int.self),
                    isOptional: true
                ),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let path = (try? arguments.value(String.self, forProperty: "path")) ?? ""
        guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "Error: path is required."
        }
        let startLine = try? arguments.value(Int.self, forProperty: "start_line")
        let endLine = try? arguments.value(Int.self, forProperty: "end_line")
        return await CodingWorkspaceEngine.runOffCooperativePool {
            CodingWorkspaceEngine.shared.readFile(path: path, startLine: startLine, endLine: endLine)
        }
    }
}

nonisolated struct SearchCodeTool: FoundationModels.Tool {
    let name = "search_code"
    let description = "q-log BM25 ranked ripgrep regex/text search. Use for exact literal/symbol lookups; prefer rank_context for broad tasks."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "SearchCodeArguments",
            description: "Code search parameters.",
            properties: [
                .init(
                    name: "query",
                    description: "Text or regular expression to search for.",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
                .init(
                    name: "path",
                    description: "Optional folder or file path (defaults to active workspace).",
                    schema: DynamicGenerationSchema(type: String.self),
                    isOptional: true
                ),
                .init(
                    name: "file_glob",
                    description: "Optional filename glob filter, e.g. '*.swift' or '*.ts'.",
                    schema: DynamicGenerationSchema(type: String.self),
                    isOptional: true
                ),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let query = (try? arguments.value(String.self, forProperty: "query")) ?? ""
        let path = try? arguments.value(String.self, forProperty: "path")
        let glob = try? arguments.value(String.self, forProperty: "file_glob")
        return await CodingWorkspaceEngine.runOffCooperativePool {
            CodingWorkspaceEngine.shared.searchCode(query: query, path: path, fileGlob: glob)
        }
    }
}

nonisolated struct EditFileTool: FoundationModels.Tool {
    let name = "edit_file"
    let description = "Atomic single-file edit/create with 3-pass indent-safe matching, Histogram diff, checkpoint backup, and instant syntax check."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "EditFileArguments",
            description: "Atomic file edit parameters.",
            properties: [
                .init(
                    name: "path",
                    description: "Relative or absolute path to the file.",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
                .init(
                    name: "old_text",
                    description: "Existing text block to replace (include 1-2 surrounding lines if needed for uniqueness). Omit or leave empty to create a new file.",
                    schema: DynamicGenerationSchema(type: String.self),
                    isOptional: true
                ),
                .init(
                    name: "new_text",
                    description: "Replacement text (or full file content when creating a new file).",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
                .init(
                    name: "replace_all",
                    description: "Optional boolean to replace all occurrences of old_text (default false).",
                    schema: DynamicGenerationSchema(type: Bool.self),
                    isOptional: true
                ),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let path = (try? arguments.value(String.self, forProperty: "path")) ?? ""
        guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "Error: path is required."
        }
        let oldText = try? arguments.value(String.self, forProperty: "old_text")
        let newText = (try? arguments.value(String.self, forProperty: "new_text")) ?? ""
        let replaceAll = (try? arguments.value(Bool.self, forProperty: "replace_all")) ?? false
        return await CodingWorkspaceEngine.runOffCooperativePool {
            CodingWorkspaceEngine.shared.editFile(
                path: path,
                oldText: oldText,
                newText: newText,
                replaceAll: replaceAll
            )
        }
    }
}

nonisolated struct ApplyPatchTool: FoundationModels.Tool {
    let name = "apply_patch"
    let description = "Atomic multi-file Codex patch (*** Begin Patch ... *** End Patch) with rollback & syntax check. For risky changes, prefer verify_in_shadow."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "ApplyPatchArguments",
            description: "Multi-file atomic patch payload.",
            properties: [
                .init(
                    name: "patch",
                    description: "Full patch text starting with '*** Begin Patch' and ending with '*** End Patch'.",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let patch = (try? arguments.value(String.self, forProperty: "patch")) ?? ""
        guard !patch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "Error: patch text cannot be empty."
        }
        return await CodingWorkspaceEngine.runOffCooperativePool {
            CodingWorkspaceEngine.shared.applyPatch(patch)
        }
    }
}

// MARK: - Live Subagent Step Visibility Bus

nonisolated enum SubagentProgressEvent: Sendable {
    case toolStarted(subagentTask: String, toolName: String, runningLabel: String)
    case toolCompleted(subagentTask: String, toolName: String, completedLabel: String)
}

/// Lock-protected event bus forwarding live read-only subagent tool calls back to the parent
/// `AgentRuntime` so the active `spawn_subagent` trace step updates in real time.
nonisolated final class SubagentProgressBus: Sendable {
    static let shared = SubagentProgressBus()

    private struct State: Sendable {
        var observer: (@Sendable (SubagentProgressEvent) -> Void)?
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    private init() {}

    func setObserver(_ observer: (@Sendable (SubagentProgressEvent) -> Void)?) {
        lock.withLock { $0.observer = observer }
    }

    func emit(_ event: SubagentProgressEvent) {
        let observer = lock.withLock { $0.observer }
        observer?(event)
    }
}

nonisolated struct SpawnSubagentTool: FoundationModels.Tool {
    let name = "spawn_subagent"
    let description = "Spawns a parallel read-only subagent with its own context window for independent codebase/doc research."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "SpawnSubagentArguments",
            description: "Isolated read-only subagent task parameters.",
            properties: [
                .init(
                    name: "task",
                    description: "Clear, self-contained research or code-inspection task for the subagent.",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
                .init(
                    name: "focus_path",
                    description: "Optional subdirectory or file path to focus on.",
                    schema: DynamicGenerationSchema(type: String.self),
                    isOptional: true
                ),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let task = (try? arguments.value(String.self, forProperty: "task"))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !task.isEmpty else { return "Error: task cannot be empty." }
        let focusPath = try? arguments.value(String.self, forProperty: "focus_path")

        let route = ActiveRouteBridge.shared.currentRoute
        let readOnlyTools = AgentToolRegistry.readOnlySubagentTools

        let subProfile = IsolatedReadOnlySubagentProfile(
            route: route,
            tools: readOnlyTools,
            taskLabel: task
        )
        let session = LanguageModelSession(profile: subProfile, history: [])

        var prompt = """
        You are an isolated read-only codebase research subagent. Use your read-only tools (rank_context, repo_map, find_files, read_skeleton, read_file, search_code, related_files, dataflow_slice, lsp_query, search_web, fetch_webpage) to investigate thoroughly and return a dense, factual summary with exact file paths, line numbers, and symbol names. Do not ask follow-up questions.
        """
        if let focusPath, !focusPath.isEmpty {
            prompt += "\nFocus path: \(focusPath)"
        }
        prompt += "\n\nTask: \(task)"

        do {
            let response = try await session.respond(to: prompt)
            let answer = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
            if answer.isEmpty {
                return "Subagent completed with no textual summary."
            }
            return answer.count > 12_000
                ? String(answer.prefix(12_000)) + "\n… [Subagent summary truncated at 12,000 chars]"
                : answer
        } catch {
            return "Subagent error: \(error.localizedDescription)"
        }
    }
}

private nonisolated struct IsolatedReadOnlySubagentProfile: LanguageModelSession.DynamicProfile {
    let route: ActiveModelRoute
    let tools: [any FoundationModels.Tool]
    let taskLabel: String

    var body: some LanguageModelSession.DynamicProfile {
        let task = taskLabel
        switch route {
        case .onDevice:
            Profile { AgentToolRegistry.onDeviceTools }
                .model(SystemLanguageModel.default)
                .toolCallingMode(.allowed)
                .transcriptErrorHandlingPolicy(.preserveTranscript)
                .onToolCall { toolCall in
                    let label = AgentToolRegistry.runningStatus(for: toolCall.toolName, argumentsJSON: toolCall.arguments.jsonString)
                    SubagentProgressBus.shared.emit(.toolStarted(subagentTask: task, toolName: toolCall.toolName, runningLabel: label))
                }
                .onToolOutput { toolCall, _ in
                    let label = AgentToolRegistry.displayTitle(for: toolCall.toolName, argumentsJSON: toolCall.arguments.jsonString)
                    SubagentProgressBus.shared.emit(.toolCompleted(subagentTask: task, toolName: toolCall.toolName, completedLabel: label))
                }
        case .privateCloud:
            Profile { tools }
                .model(PrivateCloudComputeLanguageModel())
                .toolCallingMode(.allowed)
                .transcriptErrorHandlingPolicy(.preserveTranscript)
                .onToolCall { toolCall in
                    let label = AgentToolRegistry.runningStatus(for: toolCall.toolName, argumentsJSON: toolCall.arguments.jsonString)
                    SubagentProgressBus.shared.emit(.toolStarted(subagentTask: task, toolName: toolCall.toolName, runningLabel: label))
                }
                .onToolOutput { toolCall, _ in
                    let label = AgentToolRegistry.displayTitle(for: toolCall.toolName, argumentsJSON: toolCall.arguments.jsonString)
                    SubagentProgressBus.shared.emit(.toolCompleted(subagentTask: task, toolName: toolCall.toolName, completedLabel: label))
                }
        case .coreAI(let coreModel):
            Profile {}
                .model(coreModel)
                .transcriptErrorHandlingPolicy(.preserveTranscript)
        case .external(let extModel):
            Profile { tools }
                .model(extModel)
                .toolCallingMode(.allowed)
                .transcriptErrorHandlingPolicy(.preserveTranscript)
                .onToolCall { toolCall in
                    let label = AgentToolRegistry.runningStatus(for: toolCall.toolName, argumentsJSON: toolCall.arguments.jsonString)
                    SubagentProgressBus.shared.emit(.toolStarted(subagentTask: task, toolName: toolCall.toolName, runningLabel: label))
                }
                .onToolOutput { toolCall, _ in
                    let label = AgentToolRegistry.displayTitle(for: toolCall.toolName, argumentsJSON: toolCall.arguments.jsonString)
                    SubagentProgressBus.shared.emit(.toolCompleted(subagentTask: task, toolName: toolCall.toolName, completedLabel: label))
                }
        }
    }
}

nonisolated struct RunShellTool: FoundationModels.Tool {
    let name = "run_shell"
    let description = "Runs commands in isolated /bin/zsh subshells (safe for parallel calls, real login PATH, auto-anchored compiler diagnostics on failure)."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "RunShellArguments",
            description: "Shell execution parameters.",
            properties: [
                .init(
                    name: "command",
                    description: "Shell command to execute in /bin/zsh.",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
                .init(
                    name: "working_directory",
                    description: "Optional working directory override (defaults to active workspace).",
                    schema: DynamicGenerationSchema(type: String.self),
                    isOptional: true
                ),
                .init(
                    name: "timeout_seconds",
                    description: "Optional timeout in seconds (default 120, max 600).",
                    schema: DynamicGenerationSchema(type: Int.self),
                    isOptional: true
                ),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let command = (try? arguments.value(String.self, forProperty: "command")) ?? ""
        let cwd = try? arguments.value(String.self, forProperty: "working_directory")
        let timeout = (try? arguments.value(Int.self, forProperty: "timeout_seconds")) ?? 120
        return await CodingWorkspaceEngine.shared.runShell(
            command: command,
            workingDirectory: cwd,
            timeoutSeconds: timeout
        )
    }
}

// MARK: - Native Code Intelligence, APFS Shadow Verification & Terminal Bridge Tools

nonisolated struct ReadSkeletonTool: FoundationModels.Tool {
    let name = "read_skeleton"
    let description = "Folds function bodies into line ranges (70-90% fewer tokens). Use before read_file on large files."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "ReadSkeletonArguments",
            description: "Source file skeleton parameters.",
            properties: [
                .init(
                    name: "path",
                    description: "Relative or absolute path to the source file.",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let path = (try? arguments.value(String.self, forProperty: "path")) ?? ""
        guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "Error: path is required."
        }
        return await CodingWorkspaceEngine.runOffCooperativePool {
            NativeCodeIntelligence.readSkeleton(path: path)
        }
    }
}

nonisolated struct RelatedFilesTool: FoundationModels.Tool {
    let name = "related_files"
    let description = "Git co-change coupling for a file (last 1,000 commits) to uncover hidden cross-layer dependencies."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "RelatedFilesArguments",
            description: "Git co-change coupling query parameters.",
            properties: [
                .init(
                    name: "path",
                    description: "Relative or absolute path to the target file.",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
                .init(
                    name: "max_results",
                    description: "Optional max related files to return (default 12, max 30).",
                    schema: DynamicGenerationSchema(type: Int.self),
                    isOptional: true
                ),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let path = (try? arguments.value(String.self, forProperty: "path")) ?? ""
        guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "Error: path is required."
        }
        let maxResults = (try? arguments.value(Int.self, forProperty: "max_results")) ?? 12
        return await CodingWorkspaceEngine.runOffCooperativePool {
            GitCoChangeEngine.shared.relatedFiles(for: path, maxResults: maxResults)
        }
    }
}

nonisolated struct DataflowSliceTool: FoundationModels.Tool {
    let name = "dataflow_slice"
    let description = "Reaching-definition backward/forward variable slice + 1-hop cross-file callees. Use for root-cause bug tracing."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "DataflowSliceArguments",
            description: "Program slicing parameters.",
            properties: [
                .init(
                    name: "path",
                    description: "Relative or absolute path to the source file.",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
                .init(
                    name: "line",
                    description: "1-indexed target line number where the variable is observed or crashes.",
                    schema: DynamicGenerationSchema(type: Int.self)
                ),
                .init(
                    name: "variable",
                    description: "Exact identifier name of the variable to slice.",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
                .init(
                    name: "direction",
                    description: "Optional slice direction: 'backward' (default, root-cause), 'forward' (impact), or 'both'.",
                    schema: DynamicGenerationSchema(type: String.self),
                    isOptional: true
                ),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let path = (try? arguments.value(String.self, forProperty: "path")) ?? ""
        let line = (try? arguments.value(Int.self, forProperty: "line")) ?? 0
        let variable = (try? arguments.value(String.self, forProperty: "variable")) ?? ""
        let direction = (try? arguments.value(String.self, forProperty: "direction")) ?? "backward"
        guard !path.isEmpty, line > 0, !variable.isEmpty else {
            return "Error: path, positive line, and variable are required."
        }
        return await CodingWorkspaceEngine.runOffCooperativePool {
            NativeCodeIntelligence.dataflowSlice(path: path, line: line, variable: variable, direction: direction)
        }
    }
}

nonisolated struct LSPQueryTool: FoundationModels.Tool {
    let name = "lsp_query"
    let description = "Compiler-exact LSP query (definition, references, hover, symbols, incoming_calls, outgoing_calls) via sourcekit-lsp/clangd/pyright/tsserver."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "LSPQueryArguments",
            description: "LSP semantic query parameters.",
            properties: [
                .init(
                    name: "operation",
                    description: "Operation: 'definition', 'references', 'hover', 'symbols', 'incoming_calls', or 'outgoing_calls'.",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
                .init(
                    name: "path",
                    description: "Relative or absolute path to the source file.",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
                .init(
                    name: "line",
                    description: "1-indexed line number (use 1 for 'symbols').",
                    schema: DynamicGenerationSchema(type: Int.self),
                    isOptional: true
                ),
                .init(
                    name: "character",
                    description: "1-indexed column/character offset on that line (default 1).",
                    schema: DynamicGenerationSchema(type: Int.self),
                    isOptional: true
                ),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let op = (try? arguments.value(String.self, forProperty: "operation")) ?? ""
        let path = (try? arguments.value(String.self, forProperty: "path")) ?? ""
        let line = (try? arguments.value(Int.self, forProperty: "line")) ?? 1
        let character = (try? arguments.value(Int.self, forProperty: "character")) ?? 1
        guard !op.isEmpty, !path.isEmpty else {
            return "Error: operation and path are required."
        }
        return await SerializedLSPActor.shared.query(operation: op, path: path, line: line, character: character)
    }
}

nonisolated struct RankContextTool: FoundationModels.Tool {
    let name = "rank_context"
    let description = "Use FIRST on multi-file tasks: Hybrid PPR (symbol graph + git co-change + q-log BM25) returning top-K files + optional skeletons in 1 call."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "RankContextArguments",
            description: "Hybrid PPR context ranking parameters.",
            properties: [
                .init(
                    name: "query",
                    description: "Task description, bug symptom, or symbol names to rank relevant files for.",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
                .init(
                    name: "seed_files",
                    description: "Optional comma-separated relative/absolute seed file paths to anchor the PPR walk (3x weight).",
                    schema: DynamicGenerationSchema(type: String.self),
                    isOptional: true
                ),
                .init(
                    name: "top_k",
                    description: "Optional number of top-ranked files to return (default 8, max 20).",
                    schema: DynamicGenerationSchema(type: Int.self),
                    isOptional: true
                ),
                .init(
                    name: "include_skeletons",
                    description: "Optional boolean (default false): inline folded code skeletons for the top ranked files.",
                    schema: DynamicGenerationSchema(type: Bool.self),
                    isOptional: true
                ),
                .init(
                    name: "path",
                    description: "Optional subdirectory to scope ranking (defaults to active workspace).",
                    schema: DynamicGenerationSchema(type: String.self),
                    isOptional: true
                ),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let query = (try? arguments.value(String.self, forProperty: "query")) ?? ""
        let seedsRaw = (try? arguments.value(String.self, forProperty: "seed_files")) ?? ""
        let seeds = seedsRaw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let topK = (try? arguments.value(Int.self, forProperty: "top_k")) ?? 8
        let includeSkeletons = (try? arguments.value(Bool.self, forProperty: "include_skeletons")) ?? false
        let path = try? arguments.value(String.self, forProperty: "path")
        return await CodingWorkspaceEngine.runOffCooperativePool {
            HybridPPRContextOracle.rankContext(
                query: query,
                seedFiles: seeds,
                topK: topK,
                includeSkeletons: includeSkeletons,
                path: path
            )
        }
    }
}

nonisolated struct VerifyInShadowTool: FoundationModels.Tool {
    let name = "verify_in_shadow"
    let description = "Use before risky edits: clones repo via APFS CoW, applies patch, runs verify_command, and promotes ONLY on exit 0 (set auto_bisect=true for ddmin failure isolation)."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "VerifyInShadowArguments",
            description: "APFS Copy-on-Write shadow verification parameters.",
            properties: [
                .init(
                    name: "patch",
                    description: "Full Codex-style patch text starting with '*** Begin Patch' and ending with '*** End Patch'.",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
                .init(
                    name: "verify_command",
                    description: "Shell command to verify the patched shadow workspace (e.g. 'swift build', 'pytest -q').",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
                .init(
                    name: "promote_on_success",
                    description: "Optional boolean (default true): atomically promote verified changes to the real workspace on exit 0.",
                    schema: DynamicGenerationSchema(type: Bool.self),
                    isOptional: true
                ),
                .init(
                    name: "auto_bisect",
                    description: "Optional boolean (default false): if a multi-file patch fails verification, automatically run Zeller's ddmin bisection across APFS shadows to isolate the 1-minimal failing file(s).",
                    schema: DynamicGenerationSchema(type: Bool.self),
                    isOptional: true
                ),
                .init(
                    name: "timeout_seconds",
                    description: "Optional timeout for verify_command in seconds (default 180, max 600).",
                    schema: DynamicGenerationSchema(type: Int.self),
                    isOptional: true
                ),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let patch = (try? arguments.value(String.self, forProperty: "patch")) ?? ""
        let verifyCmd = (try? arguments.value(String.self, forProperty: "verify_command")) ?? ""
        let promote = (try? arguments.value(Bool.self, forProperty: "promote_on_success")) ?? true
        let autoBisect = (try? arguments.value(Bool.self, forProperty: "auto_bisect")) ?? false
        let timeout = (try? arguments.value(Int.self, forProperty: "timeout_seconds")) ?? 180
        guard !patch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !verifyCmd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "Error: both patch and verify_command are required."
        }
        return await APFSShadowWorkspace.verifyPatchInShadow(
            patchText: patch,
            verifyCommand: verifyCmd,
            timeoutSeconds: timeout,
            promoteOnSuccess: promote,
            autoBisect: autoBisect
        )
    }
}

nonisolated struct RaceInShadowTool: FoundationModels.Tool {
    let name = "race_in_shadow"
    let description = "Use when 2-4 distinct fix hypotheses compete: races patches concurrently in APFS CoW shadows, cancels losers on first exit 0, promotes winner."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "RaceInShadowArguments",
            description: "Parallel APFS shadow race parameters (2 to 4 competing patches).",
            properties: [
                .init(
                    name: "patch_1",
                    description: "First candidate Codex-style patch ('*** Begin Patch' ... '*** End Patch').",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
                .init(
                    name: "patch_2",
                    description: "Second candidate Codex-style patch ('*** Begin Patch' ... '*** End Patch').",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
                .init(
                    name: "patch_3",
                    description: "Optional third candidate Codex-style patch.",
                    schema: DynamicGenerationSchema(type: String.self),
                    isOptional: true
                ),
                .init(
                    name: "patch_4",
                    description: "Optional fourth candidate Codex-style patch.",
                    schema: DynamicGenerationSchema(type: String.self),
                    isOptional: true
                ),
                .init(
                    name: "verify_command",
                    description: "Shell command to verify each competing shadow clone (e.g. 'swift test', 'pytest -q').",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
                .init(
                    name: "promote_winner",
                    description: "Optional boolean (default true): atomically promote the first passing candidate to the real workspace.",
                    schema: DynamicGenerationSchema(type: Bool.self),
                    isOptional: true
                ),
                .init(
                    name: "timeout_seconds",
                    description: "Optional per-candidate timeout in seconds (default 180, max 600).",
                    schema: DynamicGenerationSchema(type: Int.self),
                    isOptional: true
                ),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let p1 = (try? arguments.value(String.self, forProperty: "patch_1")) ?? ""
        let p2 = (try? arguments.value(String.self, forProperty: "patch_2")) ?? ""
        let p3 = (try? arguments.value(String.self, forProperty: "patch_3")) ?? ""
        let p4 = (try? arguments.value(String.self, forProperty: "patch_4")) ?? ""
        let verifyCmd = (try? arguments.value(String.self, forProperty: "verify_command")) ?? ""
        let promote = (try? arguments.value(Bool.self, forProperty: "promote_winner")) ?? true
        let timeout = (try? arguments.value(Int.self, forProperty: "timeout_seconds")) ?? 180

        let patches = [p1, p2, p3, p4].filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard patches.count >= 2, !verifyCmd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "Error: at least patch_1, patch_2, and verify_command are required."
        }
        return await APFSShadowWorkspace.racePatchesInShadow(
            patches: patches,
            verifyCommand: verifyCmd,
            timeoutSeconds: timeout,
            promoteWinner: promote
        )
    }
}

nonisolated struct ReadTerminalBufferTool: FoundationModels.Tool {
    let name = "read_terminal_buffer"
    let description = "Reads recent output & cwd from the user's built-in ⌘J integrated terminal."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "ReadTerminalBufferArguments",
            description: "Interactive terminal buffer read parameters.",
            properties: [
                .init(
                    name: "max_lines",
                    description: "Optional maximum trailing lines to read (default 80, max 120).",
                    schema: DynamicGenerationSchema(type: Int.self),
                    isOptional: true
                ),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let maxLines = (try? arguments.value(Int.self, forProperty: "max_lines")) ?? 80
        return TerminalBufferBridge.shared.readTail(maxLines: maxLines)
    }
}

// MARK: - Managed Background Processes, Project Diagnostics & Structured Git Inspection

nonisolated struct StartProcessTool: FoundationModels.Tool {
    let name = "start_process"
    let description = "Starts a long-running background process (dev server, file watcher, daemon) with a 256 KB ring buffer and returns its process_id."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "StartProcessArguments",
            description: "Background process launch parameters.",
            properties: [
                .init(
                    name: "command",
                    description: "Shell command to run in the background via /bin/zsh.",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
                .init(
                    name: "working_directory",
                    description: "Optional working directory override (defaults to active workspace).",
                    schema: DynamicGenerationSchema(type: String.self),
                    isOptional: true
                ),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let command = (try? arguments.value(String.self, forProperty: "command")) ?? ""
        let cwd = try? arguments.value(String.self, forProperty: "working_directory")
        return await CodingWorkspaceEngine.runOffCooperativePool {
            ManagedBackgroundProcessManager.shared.startProcess(command: command, workingDirectory: cwd)
        }
    }
}

nonisolated struct ReadProcessOutputTool: FoundationModels.Tool {
    let name = "read_process_output"
    let description = "Reads recent output lines and live status from a managed background process started via start_process."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "ReadProcessOutputArguments",
            description: "Background process log read parameters.",
            properties: [
                .init(
                    name: "process_id",
                    description: "Process identifier returned by start_process (e.g. 'proc_a1b2c3d4').",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
                .init(
                    name: "tail_lines",
                    description: "Optional number of trailing lines to return (default 80, max 200).",
                    schema: DynamicGenerationSchema(type: Int.self),
                    isOptional: true
                ),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let id = (try? arguments.value(String.self, forProperty: "process_id")) ?? ""
        let tail = (try? arguments.value(Int.self, forProperty: "tail_lines")) ?? 80
        return await CodingWorkspaceEngine.runOffCooperativePool {
            ManagedBackgroundProcessManager.shared.readOutput(processID: id, tailLines: tail)
        }
    }
}

nonisolated struct StopProcessTool: FoundationModels.Tool {
    let name = "stop_process"
    let description = "Cleanly terminates a managed background process and its entire process group (SIGTERM -> SIGKILL)."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "StopProcessArguments",
            description: "Background process stop parameters.",
            properties: [
                .init(
                    name: "process_id",
                    description: "Process identifier returned by start_process.",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let id = (try? arguments.value(String.self, forProperty: "process_id")) ?? ""
        return await CodingWorkspaceEngine.runOffCooperativePool {
            ManagedBackgroundProcessManager.shared.stopProcess(processID: id)
        }
    }
}

nonisolated struct ProjectDiagnosticsTool: FoundationModels.Tool {
    let name = "project_diagnostics"
    let description = "Auto-detects project toolchain (SwiftPM, Xcode, TypeScript, Cargo, Go, Python, Gradle) and returns structured compiler/typecheck diagnostics."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "ProjectDiagnosticsArguments",
            description: "Project diagnostics parameters.",
            properties: [
                .init(
                    name: "path",
                    description: "Optional project directory path (defaults to active workspace).",
                    schema: DynamicGenerationSchema(type: String.self),
                    isOptional: true
                ),
                .init(
                    name: "timeout_seconds",
                    description: "Optional timeout in seconds (default 90, max 300).",
                    schema: DynamicGenerationSchema(type: Int.self),
                    isOptional: true
                ),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let path = try? arguments.value(String.self, forProperty: "path")
        let timeout = (try? arguments.value(Int.self, forProperty: "timeout_seconds")) ?? 90
        return await CodingWorkspaceEngine.runOffCooperativePool {
            ProjectDiagnosticsEngine.run(path: path, timeoutSeconds: timeout)
        }
    }
}

nonisolated struct GitInspectTool: FoundationModels.Tool {
    let name = "git_inspect"
    let description = "Structured, bounded git inspection: status, diff (including 'staged'), log, or blame."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "GitInspectArguments",
            description: "Git inspection parameters.",
            properties: [
                .init(
                    name: "operation",
                    description: "Git operation: 'status', 'diff', 'log', or 'blame'.",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
                .init(
                    name: "path",
                    description: "Optional repository directory path (defaults to active workspace).",
                    schema: DynamicGenerationSchema(type: String.self),
                    isOptional: true
                ),
                .init(
                    name: "target",
                    description: "Optional target file path, branch/ref, or 'staged' (for diff). Required for 'blame'.",
                    schema: DynamicGenerationSchema(type: String.self),
                    isOptional: true
                ),
                .init(
                    name: "limit",
                    description: "Optional commit count for 'log' (default 20, max 80) or max lines for 'blame' (max 250).",
                    schema: DynamicGenerationSchema(type: Int.self),
                    isOptional: true
                ),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let op = (try? arguments.value(String.self, forProperty: "operation")) ?? "status"
        let path = try? arguments.value(String.self, forProperty: "path")
        let target = try? arguments.value(String.self, forProperty: "target")
        let limit = (try? arguments.value(Int.self, forProperty: "limit")) ?? 20
        return await CodingWorkspaceEngine.runOffCooperativePool {
            GitInspectEngine.inspect(operation: op, path: path, target: target, limit: limit)
        }
    }
}

// MARK: - 6. Approval-Gated: Open External URL

nonisolated struct OpenURLTool: FoundationModels.Tool {
    let name = "open_url"
    let description = "Opens a webpage URL in the user's default macOS browser (asks the user for confirmation first)."

    var parameters: GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "OpenURLArguments",
            description: "URL to open in the user's browser.",
            properties: [
                .init(
                    name: "url",
                    description: "Full https:// or http:// URL to open.",
                    schema: DynamicGenerationSchema(type: String.self)
                ),
            ]
        )
        return try! GenerationSchema(root: root, dependencies: [])
    }

    @concurrent
    func call(arguments: GeneratedContent) async throws -> String {
        let raw = (try? arguments.value(String.self, forProperty: "url"))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            return "Error: invalid http/https URL."
        }

        let approved = await Task { @MainActor in
            await AgentToolApprovalBridge.shared.requestApproval(
                toolName: "open_url",
                detail: raw
            )
        }.value

        guard approved else {
            return "User declined to open \(raw)."
        }

        _ = await MainActor.run {
            NSWorkspace.shared.open(url)
        }
        return "Opened \(raw) in the default browser."
    }
}

// MARK: - Lightweight HTML -> Plain Text Extractor

private nonisolated enum HTMLTextExtractor {
    static func extractReadableText(from html: String, maxChars: Int) -> String {
        var cleaned = html
        let stripPatterns = [
            #"<script\b[^>]*>[\s\S]*?</script>"#,
            #"<style\b[^>]*>[\s\S]*?</style>"#,
            #"<noscript\b[^>]*>[\s\S]*?</noscript>"#,
            #"<!--[\s\S]*?-->"#,
        ]
        for pattern in stripPatterns {
            cleaned = cleaned.replacingOccurrences(
                of: pattern,
                with: " ",
                options: [.regularExpression, .caseInsensitive]
            )
        }

        let text = stripHTML(cleaned)
        if text.count > maxChars {
            return String(text.prefix(maxChars)) + "\n\n[Truncated after \(maxChars) characters]"
        }
        return text
    }

    static func stripHTML(_ raw: String) -> String {
        var text = raw.replacingOccurrences(
            of: #"<[^>]+>"#,
            with: " ",
            options: .regularExpression
        )
        let entities: [(String, String)] = [
            ("&nbsp;", " "),
            ("&amp;", "&"),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&quot;", "\""),
            ("&#39;", "'"),
            ("&apos;", "'"),
        ]
        for (entity, replacement) in entities {
            text = text.replacingOccurrences(of: entity, with: replacement)
        }
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
