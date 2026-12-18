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
    var title: String
    var detail: String?
    var outputPreview: String?
    var startedAt: Date
    var durationMs: Int?
    var status: ToolExecutionStatus

    init(
        id: String = UUID().uuidString,
        kind: TraceStepKind,
        title: String,
        detail: String? = nil,
        outputPreview: String? = nil,
        startedAt: Date = Date(),
        durationMs: Int? = nil,
        status: ToolExecutionStatus = .running
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.outputPreview = outputPreview
        self.startedAt = startedAt
        self.durationMs = durationMs
        self.status = status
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
    var totalDurationMs: Int?

    init(
        modelLabel: String,
        phaseLabel: String = "",
        reasoningText: String = "",
        reasoningDurationMs: Int? = nil,
        networkCalls: [NetworkCallMetrics] = [],
        usage: TokenUsageMetrics? = nil,
        steps: [TraceStep] = [],
        totalDurationMs: Int? = nil
    ) {
        self.modelLabel = modelLabel
        self.phaseLabel = phaseLabel
        self.reasoningText = reasoningText
        self.reasoningDurationMs = reasoningDurationMs
        self.networkCalls = networkCalls
        self.usage = usage
        self.steps = steps
        self.totalDurationMs = totalDurationMs
    }

    var hasContent: Bool {
        !reasoningText.isEmpty || !networkCalls.isEmpty || !steps.isEmpty || usage != nil
    }

    var latestNetworkCall: NetworkCallMetrics? {
        networkCalls.last
    }

    var toolSteps: [TraceStep] {
        steps.filter { $0.kind == .tool }
    }
}

// MARK: - Real-Time Network Telemetry Event Bus

nonisolated enum ExecutionTraceBusEvent: Sendable {
    case networkCallStarted(id: UUID, host: String, path: String)
    case networkConnected(NetworkCallMetrics)
    case networkMetricsCompleted(NetworkCallMetrics)
}

/// Thread-safe bridge forwarding real `URLSessionTaskMetrics` events from `ExternalLanguageModelExecutor`
/// directly to the active `AgentRuntime` turn on `@MainActor`.
nonisolated final class ExecutionTraceBus: Sendable {
    static let shared = ExecutionTraceBus()

    private let lock = OSAllocatedUnfairLock<(@Sendable (ExecutionTraceBusEvent) -> Void)?>(initialState: nil)

    private init() {}

    func setObserver(_ observer: (@Sendable (ExecutionTraceBusEvent) -> Void)?) {
        lock.withLock { $0 = observer }
    }

    func emit(_ event: ExecutionTraceBusEvent) {
        let observer = lock.withLock { $0 }
        observer?(event)
    }
}
