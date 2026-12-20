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
        var hasWorkspace: Bool
        var switchCount: Int = 0
    }

    private let lock: OSAllocatedUnfairLock<Storage>

    init(initialRoute: ActiveModelRoute, toolsEnabled: Bool = false, hasWorkspace: Bool = true) {
        self.lock = OSAllocatedUnfairLock(
            initialState: Storage(route: initialRoute, toolsEnabled: toolsEnabled, hasWorkspace: hasWorkspace)
        )
    }

    var currentRoute: ActiveModelRoute {
        lock.withLock { $0.route }
    }

    var toolsEnabled: Bool {
        lock.withLock { $0.toolsEnabled }
    }

    var hasWorkspace: Bool {
        lock.withLock { $0.hasWorkspace }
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

    func updateHasWorkspace(_ hasWorkspace: Bool) {
        lock.withLock { storage in
            storage.hasWorkspace = hasWorkspace
        }
    }
}

// MARK: - Official macOS 27 DynamicProfile (Unbounded Long-Running Agent Loop)

/// Declarative macOS 27 `LanguageModelSession.DynamicProfile` that keeps ONE single live
/// `LanguageModelSession` per conversation thread while dynamically switching between:
/// - Apple On-Device (`SystemLanguageModel.default`) with automatic sliding-window `.historyTransform`
/// - Apple Private Cloud Compute (`PrivateCloudComputeLanguageModel`)
/// - Local Core AI (`.aimodel` / `.aimodelc`)
/// - Any of the 200+ connected cloud or local providers (`ExternalLanguageModel`)
///
/// Unbounded execution: zero arbitrary per-turn tool-call caps or forced aborts.
/// Zero system prompt: uses workspace-aware tool pruning (6 general tools when no workspace is
/// attached vs. full 22 coding tools when a workspace is active) to save ~1,600+ tokens on
/// non-coding chats while keeping KV-cache prefix order deterministic within each mode.
nonisolated struct AgentDynamicProfile: LanguageModelSession.DynamicProfile {
    static let onDeviceHistoryWindowLimit = 12

    let state: ThreadProfileState
    let onEvent: @Sendable (SessionLifecycleEvent) -> Void

    var body: some LanguageModelSession.DynamicProfile {
        let activeTools: [any FoundationModels.Tool] = state.toolsEnabled
            ? (state.hasWorkspace ? AgentToolRegistry.defaultTools : AgentToolRegistry.generalTools)
            : []

        let toolMode: GenerationOptions.ToolCallingMode = activeTools.isEmpty ? .disallowed : .allowed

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
                emit(.promptStarted(label: label))
            }
            .onResponse { _ in
                emit(.responseCompleted(label: label))
            }
            .onToolCall { toolCall in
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
