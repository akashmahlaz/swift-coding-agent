//
//  ExecutionTrace.swift
//  agent
//

import Foundation
import os

// MARK: - Real Network Telemetry (URLSessionTaskMetrics)

nonisolated struct NetworkCallMetrics: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var host: String
    var path: String
    var httpStatus: Int?
    var networkProtocol: String?
    var dnsMs: Int?
    var tcpMs: Int?
    var tlsMs: Int?
    var ttfbMs: Int?
    var totalMs: Int?
    var isOnDevice: Bool
    var startedAt: Date

    init(
        id: UUID = UUID(),
        host: String,
        path: String = "",
        httpStatus: Int? = nil,
        networkProtocol: String? = nil,
        dnsMs: Int? = nil,
        tcpMs: Int? = nil,
        tlsMs: Int? = nil,
        ttfbMs: Int? = nil,
        totalMs: Int? = nil,
        isOnDevice: Bool = false,
        startedAt: Date = Date()
    ) {
        self.id = id
        self.host = host
        self.path = path
        self.httpStatus = httpStatus
        self.networkProtocol = networkProtocol
        self.dnsMs = dnsMs
        self.tcpMs = tcpMs
        self.tlsMs = tlsMs
        self.ttfbMs = ttfbMs
        self.totalMs = totalMs
        self.isOnDevice = isOnDevice
        self.startedAt = startedAt
    }

    var compactBadge: String {
        if isOnDevice {
            return ttfbMs.map { "On-Device · \($0) ms" } ?? "On-Device"
        }
        var parts: [String] = []
        if let httpStatus { parts.append("HTTP \(httpStatus)") }
        if let proto = networkProtocol, !proto.isEmpty { parts.append(proto) }
        if let ttfbMs { parts.append("\(ttfbMs) ms TTFB") }
        return parts.isEmpty ? host : parts.joined(separator: " · ")
    }
}

// MARK: - Real Token & Cache Usage (FoundationModels.LanguageModelSession.Usage)

nonisolated struct TokenUsageMetrics: Codable, Hashable, Sendable {
    var inputTokens: Int
    var cachedInputTokens: Int
    var outputTokens: Int
    var reasoningTokens: Int
    var tokensPerSecond: Double?
    var activeToolCount: Int
    var attachmentCount: Int

    init(
        inputTokens: Int = 0,
        cachedInputTokens: Int = 0,
        outputTokens: Int = 0,
        reasoningTokens: Int = 0,
        tokensPerSecond: Double? = nil,
        activeToolCount: Int = 0,
        attachmentCount: Int = 0
    ) {
        self.inputTokens = inputTokens
        self.cachedInputTokens = cachedInputTokens
        self.outputTokens = outputTokens
        self.reasoningTokens = reasoningTokens
        self.tokensPerSecond = tokensPerSecond
        self.activeToolCount = activeToolCount
        self.attachmentCount = attachmentCount
    }

    var totalTokens: Int {
        inputTokens + outputTokens
    }
}

// MARK: - Structured Trace Step (Tools, Actions, Future Code Edits)

nonisolated enum TraceStepKind: String, Codable, Hashable, Sendable {
    case network
    case thinking
    case tool
    case context
}

nonisolated struct TraceStep: Identifiable, Codable, Hashable, Sendable {
    let id: String
    var kind: TraceStepKind
    var toolName: String
    /// Past-tense human-readable summary shown once complete (e.g. `Searched the web for "Swift 6"`).
    var title: String
    /// Present-tense status shown while running (e.g. `Searching the web for "Swift 6"`).
    var runningTitle: String
    var detail: String?
    var outputPreview: String?
    var startedAt: Date
    var durationMs: Int?
    var status: ToolExecutionStatus

    init(
        id: String = UUID().uuidString,
        kind: TraceStepKind,
        toolName: String = "",
        title: String,
        runningTitle: String? = nil,
        detail: String? = nil,
        outputPreview: String? = nil,
        startedAt: Date = Date(),
        durationMs: Int? = nil,
        status: ToolExecutionStatus = .running
    ) {
        self.id = id
        self.kind = kind
        self.toolName = toolName
        self.title = title
        self.runningTitle = runningTitle ?? title
        self.detail = detail
        self.outputPreview = outputPreview
        self.startedAt = startedAt
        self.durationMs = durationMs
        self.status = status
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, toolName, title, runningTitle, detail, outputPreview, startedAt, durationMs, status
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(TraceStepKind.self, forKey: .kind)
        toolName = try c.decodeIfPresent(String.self, forKey: .toolName) ?? ""
        title = try c.decode(String.self, forKey: .title)
        runningTitle = try c.decodeIfPresent(String.self, forKey: .runningTitle) ?? title
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        outputPreview = try c.decodeIfPresent(String.self, forKey: .outputPreview)
        startedAt = try c.decodeIfPresent(Date.self, forKey: .startedAt) ?? Date()
        durationMs = try c.decodeIfPresent(Int.self, forKey: .durationMs)
        status = try c.decodeIfPresent(ToolExecutionStatus.self, forKey: .status) ?? .completed
    }

    var activeDisplayLabel: String {
        status == .running ? runningTitle : title
    }
}

// MARK: - Ordered Interleaved Stream Parts (Chronological Timeline)

/// Preserves the exact chronological order of reasoning, tool executions, and assistant text
/// segments as emitted by macOS 27 `FoundationModels` (`Transcript.Entry`) and tool callbacks.
/// Never hardcodes tools above text or text under thinking.
nonisolated enum OrderedStreamPart: Identifiable, Codable, Hashable, Sendable {
    case reasoning(id: String, text: String, durationMs: Int?)
    case tool(TraceStep)
    case text(id: String, text: String)

    var id: String {
        switch self {
        case .reasoning(let id, _, _): return "r-\(id)"
        case .tool(let step): return "tool-\(step.id)"
        case .text(let id, _): return "txt-\(id)"
        }
    }
}

// MARK: - Render Grouping (MUVX Copilot-style Interleaved Thinking Runs)

nonisolated enum ThinkingRunSegment: Identifiable, Hashable, Sendable {
    case reasoning(id: String, text: String, durationMs: Int?)
    case tools(id: String, steps: [TraceStep])

    var id: String {
        switch self {
        case .reasoning(let id, _, _): return "seg-r-\(id)"
        case .tools(let id, _): return "seg-t-\(id)"
        }
    }
}

nonisolated enum MessageRenderGroup: Identifiable, Hashable, Sendable {
    case thinkingRun(id: String, segments: [ThinkingRunSegment])
    case text(id: String, text: String)

    var id: String {
        switch self {
        case .thinkingRun(let id, _): return id
        case .text(let id, _): return id
        }
    }
}

// MARK: - Persisted Per-Message Execution Trace

nonisolated struct ExecutionTrace: Codable, Hashable, Sendable {
    var modelLabel: String
    var phaseLabel: String
    var reasoningText: String
    var reasoningDurationMs: Int?
    var networkCalls: [NetworkCallMetrics]
    var usage: TokenUsageMetrics?
    var steps: [TraceStep]
    var orderedParts: [OrderedStreamPart]
    var totalDurationMs: Int?
    var turnID: UUID?
    var editedFiles: [String]

    init(
        modelLabel: String,
        phaseLabel: String = "",
        reasoningText: String = "",
        reasoningDurationMs: Int? = nil,
        networkCalls: [NetworkCallMetrics] = [],
        usage: TokenUsageMetrics? = nil,
        steps: [TraceStep] = [],
        orderedParts: [OrderedStreamPart] = [],
        totalDurationMs: Int? = nil,
        turnID: UUID? = nil,
        editedFiles: [String] = []
    ) {
        self.modelLabel = modelLabel
        self.phaseLabel = phaseLabel
        self.reasoningText = reasoningText
        self.reasoningDurationMs = reasoningDurationMs
        self.networkCalls = networkCalls
        self.usage = usage
        self.steps = steps
        self.orderedParts = orderedParts
        self.totalDurationMs = totalDurationMs
        self.turnID = turnID
        self.editedFiles = editedFiles
    }

    private enum CodingKeys: String, CodingKey {
        case modelLabel, phaseLabel, reasoningText, reasoningDurationMs
        case networkCalls, usage, steps, orderedParts, totalDurationMs
        case turnID, editedFiles
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        modelLabel = try c.decode(String.self, forKey: .modelLabel)
        phaseLabel = try c.decodeIfPresent(String.self, forKey: .phaseLabel) ?? ""
        reasoningText = try c.decodeIfPresent(String.self, forKey: .reasoningText) ?? ""
        reasoningDurationMs = try c.decodeIfPresent(Int.self, forKey: .reasoningDurationMs)
        networkCalls = try c.decodeIfPresent([NetworkCallMetrics].self, forKey: .networkCalls) ?? []
        usage = try c.decodeIfPresent(TokenUsageMetrics.self, forKey: .usage)
        steps = try c.decodeIfPresent([TraceStep].self, forKey: .steps) ?? []
        orderedParts = try c.decodeIfPresent([OrderedStreamPart].self, forKey: .orderedParts) ?? []
        totalDurationMs = try c.decodeIfPresent(Int.self, forKey: .totalDurationMs)
        turnID = try c.decodeIfPresent(UUID.self, forKey: .turnID)
        editedFiles = try c.decodeIfPresent([String].self, forKey: .editedFiles) ?? []
    }

    var hasContent: Bool {
        !orderedParts.isEmpty || !reasoningText.isEmpty || !networkCalls.isEmpty || !steps.isEmpty || usage != nil
    }

    var latestNetworkCall: NetworkCallMetrics? {
        networkCalls.last
    }

    var toolSteps: [TraceStep] {
        steps.filter { $0.kind == .tool }
    }

    // MARK: - Ordered Part Upsert Helpers (Preserve Chronological Order)

    static let provisionalReasoningPrefix = "live-reasoning-"

    mutating func upsertReasoning(id: String, text: String, durationMs: Int? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let idx = orderedParts.firstIndex(where: {
            if case .reasoning(let existingID, _, _) = $0 { return existingID == id }
            return false
        }) {
            if case .reasoning(_, _, let existingMs) = orderedParts[idx] {
                orderedParts[idx] = .reasoning(id: id, text: text, durationMs: durationMs ?? existingMs)
            }
        } else {
            orderedParts.append(.reasoning(id: id, text: text, durationMs: durationMs))
        }
    }

    /// Adopts a provisional `"live-reasoning-..."` entry in-place when the authoritative
    /// `FoundationModels` `Transcript.Entry.reasoning` arrives, preserving exact chronological
    /// order and preventing duplicate thinking blocks across multi-step tool turns.
    mutating func reconcileReasoning(id: String, text: String, durationMs: Int? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if let exactIdx = orderedParts.firstIndex(where: {
            if case .reasoning(let existingID, _, _) = $0 { return existingID == id }
            return false
        }) {
            if case .reasoning(_, _, let existingMs) = orderedParts[exactIdx] {
                orderedParts[exactIdx] = .reasoning(id: id, text: text, durationMs: durationMs ?? existingMs)
            }
            return
        }

        let matchingProvisionalIdx = orderedParts.firstIndex(where: { part in
            guard case .reasoning(let existingID, let existingText, _) = part,
                  existingID.hasPrefix(Self.provisionalReasoningPrefix) else { return false }
            return existingText.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed
        }) ?? orderedParts.firstIndex(where: { part in
            guard case .reasoning(let existingID, let existingText, _) = part,
                  existingID.hasPrefix(Self.provisionalReasoningPrefix) else { return false }
            let existingTrimmed = existingText.trimmingCharacters(in: .whitespacesAndNewlines)
            return !existingTrimmed.isEmpty && (trimmed.hasPrefix(existingTrimmed) || existingTrimmed.hasPrefix(trimmed))
        })

        if let provisionalIdx = matchingProvisionalIdx {
            if case .reasoning(_, _, let existingMs) = orderedParts[provisionalIdx] {
                orderedParts[provisionalIdx] = .reasoning(id: id, text: text, durationMs: existingMs ?? durationMs)
            }
            return
        }

        orderedParts.append(.reasoning(id: id, text: text, durationMs: durationMs))
    }

    mutating func upsertTool(_ step: TraceStep) {
        if let idx = orderedParts.firstIndex(where: {
            if case .tool(let existing) = $0 { return existing.id == step.id }
            return false
        }) {
            orderedParts[idx] = .tool(step)
        } else {
            orderedParts.append(.tool(step))
        }
    }

    mutating func upsertText(id: String, text: String) {
        guard !text.isEmpty else { return }
        if let idx = orderedParts.firstIndex(where: {
            if case .text(let existingID, _) = $0 { return existingID == id }
            return false
        }) {
            orderedParts[idx] = .text(id: id, text: text)
        } else {
            orderedParts.append(.text(id: id, text: text))
        }
    }

    // MARK: - Group Consecutive Reasoning + Tool Parts into Interleaved ThinkingRuns

    /// Converts `orderedParts` into interleaved `MessageRenderGroup`s in strict chronological order.
    /// Consecutive `.reasoning` and `.tool` parts merge into a single `.thinkingRun`, while `.text`
    /// parts break runs so text, thinking, and tools always appear in the exact order they happened.
    func buildRenderGroups(fallbackContent: String) -> [MessageRenderGroup] {
        var sourceParts = orderedParts

        // Backward compatibility for messages persisted before `orderedParts` existed
        if sourceParts.isEmpty {
            if !reasoningText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                sourceParts.append(.reasoning(id: "legacy-reasoning", text: reasoningText, durationMs: reasoningDurationMs))
            }
            for step in toolSteps {
                sourceParts.append(.tool(step))
            }
            if !fallbackContent.isEmpty {
                sourceParts.append(.text(id: "legacy-text", text: fallbackContent))
            }
        } else if !fallbackContent.isEmpty {
            let hasAnyText = sourceParts.contains {
                if case .text(_, let t) = $0 { return !t.isEmpty }
                return false
            }
            if !hasAnyText {
                sourceParts.append(.text(id: "fallback-text", text: fallbackContent))
            }
        }

        // 1. Coalesce adjacent parts of the same kind (deduping tools by ID and duplicate reasoning text)
        enum RawSegment {
            case reasoning(id: String, text: String, durationMs: Int?)
            case tools(id: String, steps: [TraceStep])
            case text(id: String, text: String)
        }

        var rawSegments: [RawSegment] = []
        var seenToolIDs = Set<String>()
        var seenReasoningNormalized = Set<String>()

        for part in sourceParts {
            switch part {
            case .reasoning(let id, let text, let durationMs):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                guard !seenReasoningNormalized.contains(trimmed) else { continue }
                seenReasoningNormalized.insert(trimmed)
                rawSegments.append(.reasoning(id: id, text: trimmed, durationMs: durationMs))

            case .tool(let step):
                guard !seenToolIDs.contains(step.id) else { continue }
                seenToolIDs.insert(step.id)
                if case .tools(let groupID, var existingSteps) = rawSegments.last {
                    existingSteps.append(step)
                    rawSegments[rawSegments.count - 1] = .tools(id: groupID, steps: existingSteps)
                } else {
                    rawSegments.append(.tools(id: step.id, steps: [step]))
                }

            case .text(let id, let text):
                guard !text.isEmpty else { continue }
                if case .text(let existingID, let existingText) = rawSegments.last {
                    rawSegments[rawSegments.count - 1] = .text(id: existingID, text: existingText + "\n\n" + text)
                } else {
                    rawSegments.append(.text(id: id, text: text))
                }
            }
        }

        // 2. Group consecutive reasoning + tools into `.thinkingRun`, keeping `.text` interleaved
        var groups: [MessageRenderGroup] = []
        var pendingRun: [ThinkingRunSegment] = []
        var runIndex = 0

        func flushPendingRun() {
            guard !pendingRun.isEmpty else { return }
            let runID = "run-\(runIndex)"
            runIndex += 1
            groups.append(.thinkingRun(id: runID, segments: pendingRun))
            pendingRun = []
        }

        for seg in rawSegments {
            switch seg {
            case .reasoning(let id, let text, let durationMs):
                pendingRun.append(.reasoning(id: id, text: text, durationMs: durationMs))
            case .tools(let id, let steps):
                pendingRun.append(.tools(id: id, steps: steps))
            case .text(let id, let text):
                flushPendingRun()
                groups.append(.text(id: "grp-txt-\(id)", text: text))
            }
        }
        flushPendingRun()

        return groups
    }
}

// MARK: - Real-Time Network Telemetry Event Bus

nonisolated enum ExecutionTraceBusEvent: Sendable {
    case networkCallStarted(id: UUID, host: String, path: String)
    case networkConnected(NetworkCallMetrics)
    case networkMetricsCompleted(NetworkCallMetrics)
    case reasoningDelta(callID: UUID, delta: String)
    case toolProgress(toolName: String, target: String, statusLine: String)
}

/// Thread-safe bridge forwarding real `URLSessionTaskMetrics` events from `ExternalLanguageModelExecutor`
/// directly to the active `AgentRuntime` turn on `@MainActor`.
nonisolated final class ExecutionTraceBus: Sendable {
    static let shared = ExecutionTraceBus()

    // Wrap the closure in a nominal struct so OSAllocatedUnfairLock<State> never stores a bare
    // function type as its generic parameter (avoids a Swift 6 / macOS 27 debug reabstraction
    // thunk recursion crash in `lock.withLock { $0 }`).
    private struct State: Sendable {
        var observer: (@Sendable (ExecutionTraceBusEvent) -> Void)?
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    private init() {}

    func setObserver(_ observer: (@Sendable (ExecutionTraceBusEvent) -> Void)?) {
        lock.withLock { $0.observer = observer }
    }

    func emit(_ event: ExecutionTraceBusEvent) {
        let observer = lock.withLock { $0.observer }
        observer?(event)
    }
}
