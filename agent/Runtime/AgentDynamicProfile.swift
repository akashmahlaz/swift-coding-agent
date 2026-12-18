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
    case responseCompleted(label: String)
    case historyWindowedForOnDevice(originalCount: Int, keptCount: Int)
}

// MARK: - Thread-Safe Mutable Profile State

/// Lock-protected state shared between `AgentRuntime` and a thread's live `AgentDynamicProfile`.
/// Updating `route` takes effect automatically on the very next `LanguageModelSession` request
/// without tearing down or recreating the session.
nonisolated final class ThreadProfileState: Sendable {
    private struct Storage: Sendable {
        var route: ActiveModelRoute
        var switchCount: Int = 0
    }

    private let lock: OSAllocatedUnfairLock<Storage>

    init(initialRoute: ActiveModelRoute) {
        self.lock = OSAllocatedUnfairLock(initialState: Storage(route: initialRoute))
    }

    var currentRoute: ActiveModelRoute {
        lock.withLock { $0.route }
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
}

// MARK: - Official macOS 27 DynamicProfile (Zero Hidden System Prompt)

/// Declarative macOS 27 `LanguageModelSession.DynamicProfile` that keeps ONE single live
/// `LanguageModelSession` per conversation thread while dynamically switching between:
/// - Apple On-Device (`SystemLanguageModel.default`) with automatic sliding-window `.historyTransform`
///   to protect On-Device's smaller context window without losing global transcript history
/// - Apple Private Cloud Compute (`PrivateCloudComputeLanguageModel`)
/// - Any of the 200+ connected cloud or local providers (`ExternalLanguageModel`)
///
/// Uses `Profile {}` (`EmptyDynamicInstructions`) to preserve 100% direct pass-through
/// with zero hidden system prompts or injected instructions.
nonisolated struct AgentDynamicProfile: LanguageModelSession.DynamicProfile {
    /// Maximum recent transcript entries forwarded to Apple's On-Device model to prevent
    /// context-window overflow when switching from a long cloud conversation to On-Device.
    static let onDeviceHistoryWindowLimit = 12

    let state: ThreadProfileState
    let onEvent: @Sendable (SessionLifecycleEvent) -> Void

    var body: some LanguageModelSession.DynamicProfile {
        switch state.currentRoute {
        case .onDevice:
            Profile {}
                .model(SystemLanguageModel.default)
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
            Profile {}
                .model(PrivateCloudComputeLanguageModel())
                .modifier(AgentLifecycleModifier(profileLabel: "Private Cloud", onEvent: onEvent))

        case .coreAI(let coreAIModel):
            Profile {}
                .model(coreAIModel)
                .modifier(AgentLifecycleModifier(profileLabel: coreAIModel.modelName, onEvent: onEvent))

        case .external(let externalModel):
            Profile {}
                .model(externalModel)
                .modifier(
                    AgentLifecycleModifier(
                        profileLabel: externalModel.executorConfiguration.providerName,
                        onEvent: onEvent
                    )
                )
        }
    }
}

// MARK: - Reusable Official DynamicProfileModifier (Lifecycle Telemetry)

/// Composable `LanguageModelSession.DynamicProfileModifier` that observes profile activation,
/// prompt submission, and response completion without injecting any instructions into the prompt.
nonisolated struct AgentLifecycleModifier: LanguageModelSession.DynamicProfileModifier {
    private static let logger = Logger(subsystem: "agent.foundationmodels", category: "DynamicProfile")

    let profileLabel: String
    let onEvent: @Sendable (SessionLifecycleEvent) -> Void

    func body(content: Content) -> some LanguageModelSession.DynamicProfile {
        let label = profileLabel
        let emit = onEvent

        content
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
    }
}
