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

// MARK: - Official macOS 27 DynamicProfile (Unbounded Long-Running Agent Loop)

/// Declarative macOS 27 `LanguageModelSession.DynamicProfile` that keeps ONE single live
/// `LanguageModelSession` per conversation thread while dynamically switching between:
/// - Apple On-Device (`SystemLanguageModel.default`) with automatic sliding-window `.historyTransform`
/// - Apple Private Cloud Compute (`PrivateCloudComputeLanguageModel`)
/// - Local Core AI (`.aimodel` / `.aimodelc`)
/// - Any of the 200+ connected cloud or local providers (`ExternalLanguageModel`)
///
/// Unbounded execution: zero arbitrary per-turn tool-call caps or forced aborts.
///
/// PERMANENT ARCHITECTURE RULE (NEVER VIOLATE):
/// Workspace-Aware Dynamic Tool Pruning was intentionally REMOVED because it went directly
/// against our mindset. Hiding or pruning coding tools when no workspace folder is attached
/// cripples the agent's autonomy (causing it to claim "I can't see code changes" instead of
/// inspecting paths directly) AND invalidates the KV-cache prefix whenever workspace state
/// toggles. We ALWAYS expose the full, constant, alphabetically sorted `AgentToolRegistry.defaultTools`
/// (plus any connected MCP tools) while maintaining 0 system prompt tokens.
nonisolated struct AgentDynamicProfile: LanguageModelSession.DynamicProfile {
    static let onDeviceHistoryWindowLimit = 8

    let state: ThreadProfileState
    let onEvent: @Sendable (SessionLifecycleEvent) -> Void

    var body: some LanguageModelSession.DynamicProfile {
        let activeTools: [any FoundationModels.Tool] = state.toolsEnabled
            ? AgentToolRegistry.defaultTools
            : []
        let onDeviceActiveTools: [any FoundationModels.Tool] = state.toolsEnabled
            ? AgentToolRegistry.onDeviceTools
            : []

        let toolMode: GenerationOptions.ToolCallingMode = activeTools.isEmpty ? .disallowed : .allowed
        let onDeviceToolMode: GenerationOptions.ToolCallingMode = onDeviceActiveTools.isEmpty ? .disallowed : .allowed

        switch state.currentRoute {
        case .onDevice:
            Profile {
                if !onDeviceActiveTools.isEmpty {
                    onDeviceActiveTools
                }
            }
            .model(SystemLanguageModel.default)
            .toolCallingMode(onDeviceToolMode)
            .historyTransform { entries in
                let limit = Self.onDeviceHistoryWindowLimit
                if entries.count > limit {
                    let sliced = Self.sliceHistorySafely(entries, limit: limit)
                    onEvent(.historyWindowedForOnDevice(originalCount: entries.count, keptCount: sliced.count))
                    return sliced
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
            .reasoningLevel(.moderate)
            .toolCallingMode(toolMode)
            .modifier(AgentLifecycleModifier(profileLabel: "Private Cloud", onEvent: onEvent))

        case .coreAI(let coreAIModel):
            Profile {}
                .model(coreAIModel)
                .reasoningLevel(coreAIModel.capabilities.contains(.reasoning) ? .moderate : nil)
                .modifier(AgentLifecycleModifier(profileLabel: coreAIModel.modelName, onEvent: onEvent))

        case .external(let externalModel):
            Profile {
                if !activeTools.isEmpty {
                    activeTools
                }
            }
            .model(externalModel)
            .reasoningLevel(.moderate)
            .toolCallingMode(toolMode)
            .modifier(
                AgentLifecycleModifier(
                    profileLabel: externalModel.executorConfiguration.providerName,
                    onEvent: onEvent
                )
            )
        }
    }

    /// Slices `Transcript.Entry` history for on-device context windows without ever splitting
    /// a `.toolCalls` / `.toolOutput` pair or starting on an orphaned `.toolOutput` / `.response`.
    static func sliceHistorySafely(_ entries: [Transcript.Entry], limit: Int) -> [Transcript.Entry] {
        guard entries.count > limit, limit > 0 else { return entries }
        let rawStart = entries.count - limit
        // Prefer walking forward from rawStart to the first `.prompt` so we stay <= limit.
        if let forwardPrompt = (rawStart..<entries.count).first(where: {
            if case .prompt = entries[$0] { return true }
            return false
        }) {
            return Array(entries[forwardPrompt...])
        }
        // If no `.prompt` exists inside the tail, walk backward to include the active turn's `.prompt`.
        if let backwardPrompt = stride(from: rawStart - 1, through: 0, by: -1).first(where: {
            if case .prompt = entries[$0] { return true }
            return false
        }) {
            return Array(entries[backwardPrompt...])
        }
        return Array(entries.suffix(limit))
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
