//
//  AgentDynamicProfile.swift
//  agent
//

import Foundation
import FoundationModels
import os

// MARK: - Active Model Route

/// Represents the currently active model backend inside a thread's single live `LanguageModelSession`.
nonisolated enum ActiveModelRoute: Equatable, Sendable {
    case onDevice
    case privateCloud
    case coreAI(CoreAILanguageModel)
    case external(ExternalLanguageModel)

    var displayLabel: String {
        switch self {
        case .onDevice:
            return "On-Device"
        case .privateCloud:
            return "Private Cloud"
        case .coreAI(let model):
            return model.modelName
        case .external(let model):
            return model.executorConfiguration.providerName
        }
    }

    var isOnDevice: Bool {
        if case .onDevice = self { return true }
        return false
    }
}

// MARK: - Session Lifecycle Event

nonisolated enum SessionLifecycleEvent: Sendable {
    case profileActivated(label: String)
    case promptStarted(label: String)
    case reasoningReceived(text: String)
    case responseCompleted(label: String)
    case historyWindowedForOnDevice(originalCount: Int, keptCount: Int)
    case toolCallStarted(id: String, name: String, argumentsJSON: String)
    case toolCallCompleted(id: String, name: String, outputPreview: String)
}

// MARK: - Thread-Safe Mutable Profile State

/// Lock-protected state shared between `AgentRuntime` and a thread's live `AgentDynamicProfile`.
/// Updating `route` or `toolsEnabled` takes effect automatically on the very next `LanguageModelSession`
/// request without tearing down or recreating the session.
nonisolated final class ThreadProfileState: Sendable {
    private struct Storage: Sendable {
        var route: ActiveModelRoute
        var toolsEnabled: Bool
        var switchCount: Int = 0
    }

    private let lock: OSAllocatedUnfairLock<Storage>

    init(initialRoute: ActiveModelRoute, toolsEnabled: Bool = false) {
        self.lock = OSAllocatedUnfairLock(
            initialState: Storage(route: initialRoute, toolsEnabled: toolsEnabled)
        )
    }

    var currentRoute: ActiveModelRoute {
        lock.withLock { $0.route }
    }

    var toolsEnabled: Bool {
        lock.withLock { $0.toolsEnabled }
    }

    var switchCount: Int {
        lock.withLock { $0.switchCount }
    }

    func updateRoute(_ newRoute: ActiveModelRoute) {
        lock.withLock { storage in
            if storage.route != newRoute {
                storage.route = newRoute
                storage.switchCount += 1
            }
        }
    }

    func updateToolsEnabled(_ enabled: Bool) {
        lock.withLock { storage in
            storage.toolsEnabled = enabled
        }
    }
}

// MARK: - Official macOS 27 SessionPropertyKeys (Per-Turn Tool Loop Guard)

private nonisolated enum LastToolSignatureKey: SessionPropertyKey {
    static let defaultValue: String = ""
}

private nonisolated enum TurnToolCallCountKey: SessionPropertyKey {
    static let defaultValue: Int = 0
}

private nonisolated enum ConsecutiveDuplicateToolCountKey: SessionPropertyKey {
    static let defaultValue: Int = 0
}

private nonisolated enum RepeatedToolLoopDetectedKey: SessionPropertyKey {
    static let defaultValue: Bool = false
}

extension SessionPropertyValues {
    nonisolated var lastToolSignature: String {
        get { self[LastToolSignatureKey.self] }
        set { self[LastToolSignatureKey.self] = newValue }
    }

    nonisolated var turnToolCallCount: Int {
        get { self[TurnToolCallCountKey.self] }
        set { self[TurnToolCallCountKey.self] = newValue }
    }

    nonisolated var consecutiveDuplicateToolCount: Int {
        get { self[ConsecutiveDuplicateToolCountKey.self] }
        set { self[ConsecutiveDuplicateToolCountKey.self] = newValue }
    }

    nonisolated var repeatedToolLoopDetected: Bool {
        get { self[RepeatedToolLoopDetectedKey.self] }
        set { self[RepeatedToolLoopDetectedKey.self] = newValue }
    }
}

// MARK: - Official macOS 27 DynamicProfile (Zero Hidden System Prompt + Native Tool Loop Guard)

/// Declarative macOS 27 `LanguageModelSession.DynamicProfile` that keeps ONE single live
/// `LanguageModelSession` per conversation thread while dynamically switching between:
/// - Apple On-Device (`SystemLanguageModel.default`) with automatic sliding-window `.historyTransform`
/// - Apple Private Cloud Compute (`PrivateCloudComputeLanguageModel`)
/// - Local Core AI (`.aimodel` / `.aimodelc`)
/// - Any of the 200+ connected cloud or local providers (`ExternalLanguageModel`)
///
/// Uses official macOS 27 `@SessionProperty` + `.onToolCall` + `.toolCallingMode(...)` to break
/// repeated tool-call loops natively across all model backends, and `.transcriptErrorHandlingPolicy(.preserveTranscript)`
/// to keep completed steps intact if an error occurs mid-turn.
nonisolated struct AgentDynamicProfile: LanguageModelSession.DynamicProfile {
    static let onDeviceHistoryWindowLimit = 12
    static let maxToolCallsPerTurn = 80
    static let maxConsecutiveIdenticalCalls = 3

    let state: ThreadProfileState
    let onEvent: @Sendable (SessionLifecycleEvent) -> Void

    private let repeatedToolLoopDetected = LanguageModelSession.SessionProperty(\.repeatedToolLoopDetected)

    var body: some LanguageModelSession.DynamicProfile {
        let activeTools: [any FoundationModels.Tool] = state.toolsEnabled
            ? AgentToolRegistry.defaultTools
            : []

        let toolMode: GenerationOptions.ToolCallingMode =
            (activeTools.isEmpty || repeatedToolLoopDetected.wrappedValue) ? .disallowed : .allowed

        switch state.currentRoute {
        case .onDevice:
            Profile {
                if !activeTools.isEmpty {
                    activeTools
                }
            }
            .model(SystemLanguageModel.default)
            .toolCallingMode(toolMode)
            .historyTransform { entries in
                let limit = Self.onDeviceHistoryWindowLimit
                if entries.count > limit {
                    onEvent(.historyWindowedForOnDevice(originalCount: entries.count, keptCount: limit))
                    return Array(entries.suffix(limit))
                }
                return entries
            }
            .modifier(AgentLifecycleModifier(profileLabel: "On-Device", onEvent: onEvent))

        case .privateCloud:
            Profile {
                if !activeTools.isEmpty {
                    activeTools
                }
            }
            .model(PrivateCloudComputeLanguageModel())
            .toolCallingMode(toolMode)
            .modifier(AgentLifecycleModifier(profileLabel: "Private Cloud", onEvent: onEvent))

        case .coreAI(let coreAIModel):
            Profile {}
                .model(coreAIModel)
                .modifier(AgentLifecycleModifier(profileLabel: coreAIModel.modelName, onEvent: onEvent))

        case .external(let externalModel):
            Profile {
                if !activeTools.isEmpty {
                    activeTools
                }
            }
            .model(externalModel)
            .toolCallingMode(toolMode)
            .modifier(
                AgentLifecycleModifier(
                    profileLabel: externalModel.executorConfiguration.providerName,
                    onEvent: onEvent
                )
            )
        }
    }
}

// MARK: - Reusable Official DynamicProfileModifier (Full Lifecycle, Reasoning & Tool Telemetry)

nonisolated struct AgentLifecycleModifier: LanguageModelSession.DynamicProfileModifier {
    private static let logger = Logger(subsystem: "agent.foundationmodels", category: "DynamicProfile")

    let profileLabel: String
    let onEvent: @Sendable (SessionLifecycleEvent) -> Void

    private let lastToolSignature = LanguageModelSession.SessionProperty(\.lastToolSignature)
    private let turnToolCallCount = LanguageModelSession.SessionProperty(\.turnToolCallCount)
    private let consecutiveDuplicateToolCount = LanguageModelSession.SessionProperty(\.consecutiveDuplicateToolCount)
    private let repeatedToolLoopDetected = LanguageModelSession.SessionProperty(\.repeatedToolLoopDetected)

    func body(content: Content) -> some LanguageModelSession.DynamicProfile {
        let label = profileLabel
        let emit = onEvent

        content
            .transcriptErrorHandlingPolicy(.preserveTranscript)
            .onActivate {
                Self.logger.debug("Activated DynamicProfile: \(label, privacy: .public)")
                emit(.profileActivated(label: label))
            }
            .onPrompt { _ in
                lastToolSignature.wrappedValue = ""
                turnToolCallCount.wrappedValue = 0
                consecutiveDuplicateToolCount.wrappedValue = 0
                repeatedToolLoopDetected.wrappedValue = false
                emit(.promptStarted(label: label))
            }
            .onResponse { _ in
                emit(.responseCompleted(label: label))
            }
            .onToolCall { toolCall in
                let signature = "\(toolCall.toolName)::\(toolCall.arguments.jsonString)"
                turnToolCallCount.wrappedValue += 1
                if signature == lastToolSignature.wrappedValue {
                    consecutiveDuplicateToolCount.wrappedValue += 1
                } else {
                    consecutiveDuplicateToolCount.wrappedValue = 1
                }
                if consecutiveDuplicateToolCount.wrappedValue >= AgentDynamicProfile.maxConsecutiveIdenticalCalls
                    || turnToolCallCount.wrappedValue >= AgentDynamicProfile.maxToolCallsPerTurn {
                    repeatedToolLoopDetected.wrappedValue = true
                }
                lastToolSignature.wrappedValue = signature

                emit(
                    .toolCallStarted(
                        id: toolCall.id,
                        name: toolCall.toolName,
                        argumentsJSON: toolCall.arguments.jsonString
                    )
                )
            }
            .onToolOutput { toolCall, output in
                let preview = Self.extractText(from: output.segments)
                emit(
                    .toolCallCompleted(
                        id: toolCall.id,
                        name: toolCall.toolName,
                        outputPreview: String(preview.prefix(400))
                    )
                )
            }
    }

    private static func extractText(from segments: [Transcript.Segment]) -> String {
        segments.compactMap { segment -> String? in
            switch segment {
            case .text(let t): return t.content
            case .structure(let s): return s.content.jsonString
            case .attachment: return nil
            @unknown default: return nil
            }
        }.joined(separator: "\n")
    }
}
