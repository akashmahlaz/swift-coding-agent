//
//  AgentRuntime.swift
//  agent
//

import AppKit
import CoreGraphics
import Foundation
import FoundationModels
import Observation
import Security
import SwiftData

// MARK: - Pending Approval

struct PendingToolApproval: Identifiable {
    let id = UUID()
    let toolName: String
    let detail: String
    let resolve: @MainActor (Bool) -> Void
}

/// A message typed while the agent was still working.
struct QueuedMessage: Identifiable {
    let id = UUID()
    let threadID: UUID
    let text: String
    let attachments: [DraftAttachment]
}

// MARK: - Unified macOS 27 FoundationModels DynamicProfile Agent Runtime (Zero System Prompt)

@Observable
final class AgentRuntime {
    var isGenerating: Bool = false
    var activeStatusText: String = ""
    var activeProfileLabel: String = "On-Device"
    var pendingApproval: PendingToolApproval?
    var lastErrorMessage: String?
    /// Sent one by one as each turn finishes. Stop and errors leave them waiting for the user.
    private(set) var queuedMessages: [QueuedMessage] = []

    /// In-memory live streaming state (zero SwiftData JSON encode/decode per token).
    var streamingMessageID: UUID? = nil
    var streamingTrace: ExecutionTrace? = nil
    var streamingDisplayText: String = ""

    /// Autonomous agent tools are always available to the model (no manual toggle needed).
    var toolsEnabled: Bool = true {
        didSet {
            for live in liveSessions.values {
                live.profileState.updateToolsEnabled(toolsEnabled)
            }
        }
    }

    // Active tab for native macOS Settings scene
    var settingsSelectedTab: String = "providers"

    // Deep-link & AppIntents navigation triggers
    var pendingOpenThreadID: UUID? = nil
    var pendingSearchQuery: String? = nil
    var pendingNewThreadPrompt: String? = nil
    var pendingNewThreadRequestCount: Int = 0
    var pendingExportRequestCount: Int = 0
    var pendingToggleTerminalCount: Int = 0
    var pendingTerminalCommand: String? = nil
    var pendingTerminalCommandCount: Int = 0

    private struct LiveThreadSession {
        let session: LanguageModelSession
        let profileState: ThreadProfileState
    }

    private static let maxCachedSessions = 8
    private var activeTask: Task<Void, Never>?
    private var liveSessions: [UUID: LiveThreadSession] = [:]
    private var liveSessionOrder: [UUID] = []
    private var lastInjectedWorkspaceByThread: [UUID: String] = [:]
    /// Transcript entries of the running turn, kept so an interrupted turn is not forgotten.
    private var activeTurnEntries: ArraySlice<Transcript.Entry> = []
    private var activeAssistantMessage: AgentMessage?
    private var activeToolEventsByCallID: [String: ToolExecutionEvent] = [:]
    private var activeToolStartDates: [String: Date] = [:]
    private var activeTrace: ExecutionTrace?
    private var activeTurnID: UUID?
    private(set) var activeThreadID: UUID?
    private var activeTurnStartTime: Date?
    private var reasoningStartedAt: Date?
    private var reasoningStartDates: [String: Date] = [:]
    private var liveReasoningByCallID: [UUID: String] = [:]
    private var liveReasoningStartByCallID: [UUID: Date] = [:]
    private var finalizedReasoningIDs: Set<String> = []
    private var firstOutputTokenAt: Date?
    private var pendingLiveTraceFlushTask: Task<Void, Never>?
    private var lastLiveTracePublishUptime: UInt64 = 0
    /// Live UI flush interval. Adapts to measured render cost so streaming never takes more than
    /// about a quarter of the main thread, however long the answer gets.
    private static let liveTraceIntervalRangeNs: ClosedRange<UInt64> = 60_000_000...300_000_000
    private var liveTraceIntervalNs: UInt64 = 60_000_000
    private var renderCostProbe: Task<Void, Never>?

    func isGenerating(in threadID: UUID) -> Bool {
        isGenerating && activeThreadID == threadID
    }

    func effectiveTrace(for message: AgentMessage) -> ExecutionTrace? {
        if message.id == streamingMessageID, let live = streamingTrace {
            return live
        }
        return message.executionTrace
    }

    func effectiveContent(for message: AgentMessage) -> String {
        if message.id == streamingMessageID {
            return streamingDisplayText
        }
        return message.content
    }

    init() {
        AgentToolApprovalBridge.shared.configure(runtime: self)
    }

    func selectSettingsTab(_ tab: String) {
        settingsSelectedTab = tab
    }

    func requestOpenThread(id: UUID) {
        pendingOpenThreadID = id
    }

    func requestNewConversation(prompt: String? = nil) {
        pendingNewThreadPrompt = prompt
        pendingNewThreadRequestCount += 1
    }

    func requestSidebarSearch(query: String) {
        pendingSearchQuery = query
    }

    func requestExportActiveConversation() {
        pendingExportRequestCount += 1
    }

    func requestToggleTerminal() {
        pendingToggleTerminalCount += 1
    }

    /// Hands a shell command from an agent tool step straight into the integrated `⌘J` PTY terminal.
    func requestRunInTerminal(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        pendingTerminalCommand = trimmed
        pendingTerminalCommandCount += 1
    }

    /// Checks the app's own code signature for `com.apple.developer.private-cloud-compute`
    /// BEFORE ever touching `PrivateCloudComputeLanguageModel()`, preventing ModelManagerError 1046.
    static let hasPrivateCloudEntitlement: Bool = {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let secCode = code else {
            return false
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(secCode, [], &staticCode) == errSecSuccess, let sCode = staticCode else {
            return false
        }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(sCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let entitlements = dict[kSecCodeInfoEntitlementsDict as String] as? [String: Any] else {
            return false
        }
        return (entitlements["com.apple.developer.private-cloud-compute"] as? Bool) == true
    }()

    var onDeviceAvailabilityLabel: String {
        switch SystemLanguageModel.default.availability {
        case .available:
            return "Ready"
        case .unavailable(.deviceNotEligible):
            return "Device Not Eligible"
        case .unavailable(.appleIntelligenceNotEnabled):
            return "Enable Apple Intelligence"
        case .unavailable(.modelNotReady):
            return "Downloading"
        case .unavailable:
            return "Unavailable"
        }
    }

    var isOnDeviceModelAvailable: Bool {
        if case .available = SystemLanguageModel.default.availability {
            return true
        }
        return false
    }

    var isOnDeviceVisionSupported: Bool {
        SystemLanguageModel.default.capabilities.contains(.vision)
    }

    var privateCloudStatusLabel: String {
        Self.hasPrivateCloudEntitlement ? "Entitled" : "Needs Apple PCC Entitlement"
    }

    var modelAvailabilityLabel: String {
        isOnDeviceModelAvailable ? "Apple Intelligence Ready" : onDeviceAvailabilityLabel
    }

    func stopGenerating() {
        activeTask?.cancel()
        activeTask = nil
        pendingLiveTraceFlushTask?.cancel()
        pendingLiveTraceFlushTask = nil
        ExecutionTraceBus.shared.setObserver(nil)
        SubagentProgressBus.shared.setObserver(nil)
        if let pending = pendingApproval {
            pending.resolve(false)
            pendingApproval = nil
        }

        // Finalize the in-flight assistant message immediately so no zombie Working/blue-dot
        // rows survive AND a factual interrupted-tool summary is preserved for next-turn continuity.
        if let msg = activeAssistantMessage {
            let totalMs = activeTurnStartTime.map { max(1, Int((Date().timeIntervalSince($0) * 1000).rounded())) } ?? 1
            if var trace = activeTrace {
                trace.totalDurationMs = totalMs
                trace.phaseLabel = ""
                if trace.reasoningDurationMs == nil, let rStart = reasoningStartedAt {
                    trace.reasoningDurationMs = max(1, Int((Date().timeIntervalSince(rStart) * 1000).rounded()))
                }
                for idx in trace.steps.indices where trace.steps[idx].status == .running {
                    trace.steps[idx].status = .denied
                    trace.upsertTool(trace.steps[idx])
                }
                if let turnID = activeTurnID {
                    trace.turnID = turnID
                    trace.editedFiles = EditCheckpointStore.endTurn(id: turnID)
                }
                msg.executionTrace = trace
                if msg.content.isEmpty {
                    if !streamingDisplayText.isEmpty {
                        msg.content = streamingDisplayText
                    } else {
                        msg.content = Self.interruptedTurnSummary(from: trace)
                    }
                }
            } else {
                if let turnID = activeTurnID {
                    _ = EditCheckpointStore.endTurn(id: turnID)
                }
                if msg.content.isEmpty {
                    msg.content = !streamingDisplayText.isEmpty ? streamingDisplayText : "Generation stopped."
                }
            }
            msg.isStreaming = false
            msg.latencyMs = totalMs
            try? msg.modelContext?.save()
        } else if let turnID = activeTurnID {
            _ = EditCheckpointStore.endTurn(id: turnID)
        }

        if let threadID = activeThreadID {
            suspendSession(for: threadID, after: activeAssistantMessage?.id)
        }

        isGenerating = false
        activeStatusText = ""
        activeAssistantMessage = nil
        activeToolEventsByCallID = [:]
        activeToolStartDates = [:]
        activeTrace = nil
        activeTurnID = nil
        activeThreadID = nil
        activeTurnStartTime = nil
        streamingMessageID = nil
        streamingTrace = nil
        streamingDisplayText = ""
        reasoningStartedAt = nil
        reasoningStartDates = [:]
        liveReasoningByCallID = [:]
        liveReasoningStartByCallID = [:]
        finalizedReasoningIDs = []
        firstOutputTokenAt = nil
    }

    /// Closes an interrupted session but keeps everything the agent did in it, so the next message
    /// continues from there.
    private func suspendSession(for threadID: UUID, after messageID: UUID?) {
        guard let live = liveSessions.removeValue(forKey: threadID) else { return }
        liveSessionOrder.removeAll { $0 == threadID }
        saveTranscript(of: live.session, for: threadID, after: messageID)
        lastInjectedWorkspaceByThread.removeValue(forKey: threadID)
        activeTurnEntries = []
    }

    private func saveTranscript(of session: LanguageModelSession, for threadID: UUID, after messageID: UUID?) {
        guard let messageID else { return }
        var entries = Array(session.transcript)
        let known = Set(entries.map(\.id))
        entries += activeTurnEntries.filter { !known.contains($0.id) }
        entries = TranscriptStore.repaired(entries)
        let workspace = lastInjectedWorkspaceByThread[threadID]
        TranscriptStore.save(
            .init(
                lastMessageID: messageID,
                workspacePath: TranscriptStore.describes(workspace: workspace, in: entries) ? workspace : nil,
                transcript: Transcript(entries: entries)
            ),
            for: threadID
        )
    }

    /// History for a thread without a live session: the saved transcript, plus any newer chat messages.
    private func restoredHistory(for threadID: UUID, messages: [AgentMessage]) -> [Transcript.Entry] {
        guard let saved = TranscriptStore.load(for: threadID),
              let covered = messages.lastIndex(where: { $0.id == saved.lastMessageID }) else {
            return buildHistoryEntries(from: messages)
        }
        lastInjectedWorkspaceByThread[threadID] = saved.workspacePath
        return Array(saved.transcript) + buildHistoryEntries(from: Array(messages[(covered + 1)...]))
    }

    // MARK: Queued messages

    func queuedMessages(in threadID: UUID) -> [QueuedMessage] {
        queuedMessages.filter { $0.threadID == threadID }
    }

    /// Takes a waiting message back, for editing or to drop it.
    @discardableResult
    func removeQueuedMessage(id: UUID) -> QueuedMessage? {
        guard let index = queuedMessages.firstIndex(where: { $0.id == id }) else { return nil }
        return queuedMessages.remove(at: index)
    }

    /// Interrupts the running turn and sends a waiting message right away.
    func sendQueuedMessageNow(id: UUID, in thread: AgentThread, modelContext: ModelContext) {
        guard !isGenerating || activeThreadID == thread.id, let message = removeQueuedMessage(id: id) else { return }
        if isGenerating { stopGenerating() }
        send(prompt: message.text, attachments: message.attachments, in: thread, modelContext: modelContext)
    }

    private func sendNextQueuedMessage(in thread: AgentThread, modelContext: ModelContext) {
        guard !isGenerating, let next = queuedMessages.first(where: { $0.threadID == thread.id }) else { return }
        removeQueuedMessage(id: next.id)
        send(prompt: next.text, attachments: next.attachments, in: thread, modelContext: modelContext)
    }

    /// Forgets a thread's session and saved transcript (thread deleted, or an earlier message edited).
    func resetSession(for threadID: UUID) {
        TranscriptStore.remove(for: threadID)
        liveSessions.removeValue(forKey: threadID)
        liveSessionOrder.removeAll { $0 == threadID }
        lastInjectedWorkspaceByThread.removeValue(forKey: threadID)
    }

    /// Seamlessly updates the active `DynamicProfile` route inside an existing live
    /// `LanguageModelSession` without tearing down the session or losing transcript continuity.
    func updateActiveModel(
        for threadID: UUID,
        selectedModelID: String,
        modelContext: ModelContext
    ) {
        guard let live = liveSessions[threadID] else { return }
        if let route = resolveModelRoute(for: selectedModelID, in: modelContext) {
            live.profileState.updateRoute(route)
            activeProfileLabel = route.displayLabel
            prewarmIfLocal(session: live.session, route: route)
        }
    }

    /// Prewarms Apple's official `LanguageModelSession` KV cache & model resources ahead of user input
    /// for local On-Device and Core AI routes to eliminate cold-start TTFT.
    func prewarmSession(for thread: AgentThread, modelContext: ModelContext) {
        WorkspaceContextBridge.shared.setActiveWorkspacePath(thread.resolvedWorkspaceURL?.path)
        guard !isGenerating else { return }
        guard let route = resolveModelRoute(for: thread.selectedModelID, in: modelContext) else { return }
        switch route {
        case .onDevice:
            guard isOnDeviceModelAvailable else { return }
        case .coreAI:
            break
        case .privateCloud, .external:
            return
        }
        let initialHistory = liveSessions[thread.id] == nil
            ? restoredHistory(for: thread.id, messages: thread.sortedMessages)
            : []
        let session = dynamicSession(for: thread.id, route: route, initialHistory: initialHistory)
        prewarmIfLocal(session: session, route: route)
    }

    private func prewarmIfLocal(session: LanguageModelSession, route: ActiveModelRoute) {
        guard !session.isResponding else { return }
        switch route {
        case .onDevice where isOnDeviceModelAvailable, .coreAI:
            session.prewarm()
        default:
            break
        }
    }

    func send(
        prompt: String,
        attachments: [DraftAttachment] = [],
        in thread: AgentThread,
        modelContext: ModelContext
    ) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return }
        guard !isGenerating else {
            if activeThreadID == thread.id {
                queuedMessages.append(QueuedMessage(threadID: thread.id, text: trimmed, attachments: attachments))
            }
            return
        }

        if thread.messages.isEmpty || thread.title == "New Conversation" {
            updateAutoTitle(for: thread, prompt: trimmed, firstAttachmentName: attachments.first?.filename)
        }

        let priorMessages = thread.sortedMessages
        let storedAttachments = attachments.map { $0.toStored() }
        let userMessage = AgentMessage(
            role: .user,
            content: trimmed,
            attachments: storedAttachments,
            thread: thread
        )
        thread.messages.append(userMessage)
        thread.updatedAt = Date()

        streamReply(
            for: userMessage,
            priorMessages: priorMessages,
            in: thread,
            modelContext: modelContext
        )
    }

    /// Edits a previous user message in-place, trims all subsequent messages from the thread,
    /// resets the live `LanguageModelSession` transcript to that point, and streams a fresh reply.
    func editAndResend(
        userMessage: AgentMessage,
        newContent: String,
        in thread: AgentThread,
        modelContext: ModelContext
    ) {
        let trimmed = newContent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isGenerating else { return }
        guard !trimmed.isEmpty || !userMessage.attachments.isEmpty else { return }

        let ordered = thread.sortedMessages
        guard let targetIndex = ordered.firstIndex(where: { $0.id == userMessage.id }) else { return }

        let priorMessages = Array(ordered.prefix(targetIndex))
        let trailingMessages = Array(ordered.dropFirst(targetIndex + 1))
        for stale in trailingMessages {
            thread.messages.removeAll { $0.id == stale.id }
            modelContext.delete(stale)
        }

        userMessage.content = trimmed
        if targetIndex == 0 {
            updateAutoTitle(for: thread, prompt: trimmed, firstAttachmentName: userMessage.attachments.first?.filename)
        }
        thread.updatedAt = Date()
        try? modelContext.save()

        resetSession(for: thread.id)
        streamReply(
            for: userMessage,
            priorMessages: priorMessages,
            in: thread,
            modelContext: modelContext
        )
    }

    /// Regenerates an assistant response by rewinding to the preceding user message,
    /// rebuilding the live session transcript, and streaming a new reply.
    func regenerate(
        assistantMessage: AgentMessage,
        in thread: AgentThread,
        modelContext: ModelContext
    ) {
        guard !isGenerating else { return }
        let ordered = thread.sortedMessages
        guard let assistantIndex = ordered.firstIndex(where: { $0.id == assistantMessage.id }) else { return }
        guard let userIndex = ordered[..<assistantIndex].lastIndex(where: { $0.role == .user }) else { return }

        let userMessage = ordered[userIndex]
        let priorMessages = Array(ordered.prefix(userIndex))
        let trailingMessages = Array(ordered.dropFirst(userIndex + 1))
        for stale in trailingMessages {
            thread.messages.removeAll { $0.id == stale.id }
            modelContext.delete(stale)
        }

        thread.updatedAt = Date()
        try? modelContext.save()

        resetSession(for: thread.id)
        streamReply(
            for: userMessage,
            priorMessages: priorMessages,
            in: thread,
            modelContext: modelContext
        )
    }

    /// Branches (forks) an existing conversation up to and including `message` into a brand-new
    /// independent `AgentThread` with the same model, profile, and workspace attachment.
    func forkThread(
        from message: AgentMessage,
        in sourceThread: AgentThread,
        modelContext: ModelContext
    ) -> AgentThread {
        let baseTitle = sourceThread.title.hasSuffix(" (Fork)")
            ? String(sourceThread.title.dropLast(" (Fork)".count))
            : sourceThread.title
        let forked = AgentThread(
            title: "\(baseTitle) (Fork)",
            profile: sourceThread.profile,
            selectedModelID: sourceThread.selectedModelID,
            workspacePath: sourceThread.workspacePath
        )
        forked.workspaceBookmarkData = sourceThread.workspaceBookmarkData
        modelContext.insert(forked)

        let ordered = sourceThread.sortedMessages
        if let targetIdx = ordered.firstIndex(where: { $0.id == message.id }) {
            for orig in ordered[...targetIdx] {
                let copy = AgentMessage(
                    role: orig.role,
                    content: orig.content,
                    attachments: orig.attachments,
                    isStreaming: false,
                    profileName: orig.profileName,
                    thread: forked
                )
                copy.createdAt = orig.createdAt
                copy.latencyMs = orig.latencyMs
                copy.executionTrace = orig.executionTrace
                forked.messages.append(copy)
            }
        }
        forked.updatedAt = Date()
        try? modelContext.save()
        return forked
    }

    private func handleSubagentProgressEvent(_ event: SubagentProgressEvent) {
        guard var trace = activeTrace else { return }
        let subagentTask: String
        let statusLabel: String
        switch event {
        case .toolStarted(let task, _, let runningLabel):
            subagentTask = task
            statusLabel = "Subagent · \(runningLabel)"
        case .toolCompleted(let task, _, let completedLabel):
            subagentTask = task
            statusLabel = "Subagent · \(completedLabel)"
        }
        // Match the running spawn_subagent step for this task (falling back to the latest running subagent step)
        let targetIndex = trace.steps.lastIndex(where: {
            $0.toolName == "spawn_subagent" && $0.status == .running && ($0.detail?.contains(subagentTask) == true)
        }) ?? trace.steps.lastIndex(where: {
            $0.toolName == "spawn_subagent" && $0.status == .running
        })
        if let idx = targetIndex {
            trace.steps[idx].runningTitle = statusLabel
            trace.upsertTool(trace.steps[idx])
        }
        trace.phaseLabel = statusLabel
        if isGenerating {
            activeStatusText = statusLabel
        }
        activeTrace = trace
        publishLiveTrace(trace, immediate: true)
    }

    private func updateAutoTitle(for thread: AgentThread, prompt: String, firstAttachmentName: String?) {
        if !prompt.isEmpty {
            let cleanTitle = prompt
                .replacingOccurrences(of: "\n", with: " ")
                .prefix(44)
            thread.title = String(cleanTitle) + (prompt.count > 44 ? "…" : "")
        } else if let firstAttachmentName {
            thread.title = firstAttachmentName
        }
    }

    private func persistActiveTrace() {
        guard let msg = activeAssistantMessage, let trace = activeTrace else { return }
        msg.executionTrace = trace
    }

    /// Pushes the latest in-memory trace and response text to `@Observable` UI state.
    /// Discrete lifecycle events (tool calls, network connect, final flush) publish immediately;
    /// high-rate token deltas coalesce to trailing-edge flushes at `liveTraceIntervalNs`.
    private func publishLiveTrace(_ trace: ExecutionTrace, immediate: Bool = false) {
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = now >= lastLiveTracePublishUptime ? (now - lastLiveTracePublishUptime) : liveTraceIntervalNs
        if immediate || elapsed >= liveTraceIntervalNs {
            pendingLiveTraceFlushTask?.cancel()
            pendingLiveTraceFlushTask = nil
            applyLiveTraceToUI(trace)
            lastLiveTracePublishUptime = now
            return
        }
        guard pendingLiveTraceFlushTask == nil else { return }
        let remaining = liveTraceIntervalNs - elapsed
        pendingLiveTraceFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: remaining)
            guard !Task.isCancelled, let self else { return }
            self.pendingLiveTraceFlushTask = nil
            if let latest = self.activeTrace {
                self.applyLiveTraceToUI(latest)
                self.lastLiveTracePublishUptime = DispatchTime.now().uptimeNanoseconds
            }
        }
    }

    private func applyLiveTraceToUI(_ trace: ExecutionTrace) {
        self.streamingTrace = trace
        let liveText = trace.orderedParts.compactMap { part -> String? in
            if case .text(_, let t) = part { return t }
            return nil
        }.joined(separator: "\n\n")
        if !liveText.isEmpty {
            self.streamingDisplayText = liveText
        }
        if isGenerating, !trace.phaseLabel.isEmpty, activeStatusText != trace.phaseLabel {
            activeStatusText = trace.phaseLabel
        }
        measureRenderCost()
    }

    /// The main actor resumes this sleep only after SwiftUI has finished laying out the flush,
    /// so the overshoot is the real cost of one update.
    private func measureRenderCost() {
        guard renderCostProbe == nil else { return }
        let start = DispatchTime.now().uptimeNanoseconds
        renderCostProbe = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000)
            guard let self else { return }
            let cost = DispatchTime.now().uptimeNanoseconds - start
            let range = Self.liveTraceIntervalRangeNs
            self.liveTraceIntervalNs = min(range.upperBound, max(range.lowerBound, cost * 4))
            self.renderCostProbe = nil
        }
    }

    private func handleTraceBusEvent(_ event: ExecutionTraceBusEvent) {
        guard var trace = activeTrace else { return }
        var publishImmediately = true
        switch event {
        case .networkCallStarted(let id, let host, let path):
            if trace.orderedParts.isEmpty {
                trace.phaseLabel = "Connecting to \(host)…"
                activeStatusText = "Connecting to \(host)…"
            }
            let pending = NetworkCallMetrics(id: id, host: host, path: path, isOnDevice: false)
            trace.networkCalls.append(pending)

        case .networkConnected(let metrics):
            if let idx = trace.networkCalls.firstIndex(where: { $0.id == metrics.id }) {
                trace.networkCalls[idx] = metrics
            } else {
                trace.networkCalls.append(metrics)
            }
            if liveReasoningByCallID.isEmpty && trace.orderedParts.isEmpty {
                let ttfbLabel = metrics.ttfbMs.map { " · \($0) ms" } ?? ""
                trace.phaseLabel = "Connected to \(metrics.host)\(ttfbLabel)"
                activeStatusText = trace.phaseLabel
            }

        case .networkMetricsCompleted(let metrics):
            if let idx = trace.networkCalls.firstIndex(where: { $0.id == metrics.id }) {
                trace.networkCalls[idx] = metrics
            } else {
                trace.networkCalls.append(metrics)
            }

        case .reasoningDelta(let callID, let delta):
            guard !delta.isEmpty else { return }
            let now = Date()
            let provisionalID = "\(ExecutionTrace.provisionalReasoningPrefix)\(callID.uuidString)"
            let hadVisibleReasoning = trace.orderedParts.contains {
                if case .reasoning(let existingID, _, _) = $0 { return existingID == provisionalID }
                return false
            }
            let maxLiveReasoningChars = 100_000
            let prevReasoning = liveReasoningByCallID[callID] ?? ""
            let accumulated: String
            if prevReasoning.utf8.count >= maxLiveReasoningChars {
                accumulated = prevReasoning
            } else {
                let combined = prevReasoning + delta
                accumulated = combined.utf8.count > maxLiveReasoningChars
                    ? String(combined.prefix(maxLiveReasoningChars)) + "\n… [reasoning truncated for memory safety]"
                    : combined
            }
            liveReasoningByCallID[callID] = accumulated
            if liveReasoningStartByCallID[callID] == nil {
                liveReasoningStartByCallID[callID] = now
            }
            if reasoningStartedAt == nil {
                reasoningStartedAt = now
            }
            let callStart = liveReasoningStartByCallID[callID] ?? now
            let callElapsedMs = max(1, Int((now.timeIntervalSince(callStart) * 1000).rounded()))
            trace.upsertReasoning(id: provisionalID, text: accumulated, durationMs: callElapsedMs)
            let nowHasVisibleReasoning = trace.orderedParts.contains {
                if case .reasoning(let existingID, _, _) = $0 { return existingID == provisionalID }
                return false
            }

            let totalElapsedMs = max(1, Int((now.timeIntervalSince(reasoningStartedAt ?? now) * 1000).rounded()))
            trace.reasoningText = accumulated
            trace.reasoningDurationMs = totalElapsedMs
            trace.phaseLabel = "Thinking… \(String(format: "%.1fs", Double(totalElapsedMs) / 1000.0))"
            publishImmediately = !hadVisibleReasoning && nowHasVisibleReasoning

        case .toolProgress(let toolName, let target, let statusLine):
            let cleanLine = statusLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanLine.isEmpty else { return }
            let targetIdx = trace.steps.lastIndex(where: {
                $0.toolName == toolName && $0.status == .running && ($0.detail?.contains(target) == true)
            }) ?? trace.steps.lastIndex(where: {
                $0.toolName == toolName && $0.status == .running
            })
            if let idx = targetIdx {
                trace.steps[idx].runningTitle = cleanLine
                trace.upsertTool(trace.steps[idx])
            }
            trace.phaseLabel = cleanLine
            if isGenerating {
                activeStatusText = cleanLine
            }
        }
        activeTrace = trace
        publishLiveTrace(trace, immediate: publishImmediately)
    }

    private func streamReply(
        for userMessage: AgentMessage,
        priorMessages: [AgentMessage],
        in thread: AgentThread,
        modelContext: ModelContext
    ) {
        lastErrorMessage = nil

        let trimmed = userMessage.content.trimmingCharacters(in: .whitespacesAndNewlines)
        let storedAttachments = userMessage.attachments

        // Capture prior history only when cold-starting a session for a persisted thread
        let priorHistory = liveSessions[thread.id] == nil
            ? restoredHistory(for: thread.id, messages: priorMessages)
            : []

        let selectedModelID = thread.selectedModelID
        let assistantMessage = AgentMessage(
            role: .assistant,
            content: "",
            isStreaming: true,
            profileName: selectedModelID,
            thread: thread
        )
        thread.messages.append(assistantMessage)

        let startTime = Date()
        let activeWorkspacePath = thread.resolvedWorkspaceURL?.path
        // PERMANENT ARCHITECTURE RULE: Never prune tools based on workspace attachment.
        let isOnDeviceRoute = selectedModelID == "apple.on_device"
            || (!selectedModelID.hasPrefix("custom.") && !selectedModelID.hasPrefix("coreai.") && selectedModelID != "apple.private_cloud")
        let activeToolCount = toolsEnabled
            ? (isOnDeviceRoute ? AgentToolRegistry.onDeviceTools.count : AgentToolRegistry.defaultTools.count)
            : 0

        let turnID = UUID()
        EditCheckpointStore.beginTurn(id: turnID)

        isGenerating = true
        activeAssistantMessage = assistantMessage
        activeToolEventsByCallID = [:]
        activeToolStartDates = [:]
        activeTurnID = turnID
        activeThreadID = thread.id
        activeTurnStartTime = startTime
        reasoningStartedAt = nil
        reasoningStartDates = [:]
        liveReasoningByCallID = [:]
        liveReasoningStartByCallID = [:]
        finalizedReasoningIDs = []
        firstOutputTokenAt = nil

        let initialPhase: String
        if storedAttachments.isEmpty {
            initialPhase = "Preparing request…"
        } else if storedAttachments.contains(where: { !$0.isImage }) {
            initialPhase = "Reading attachments…"
        } else {
            initialPhase = "Analyzing image…"
        }
        activeStatusText = initialPhase

        let initialTrace = ExecutionTrace(
            modelLabel: selectedModelID,
            phaseLabel: initialPhase,
            usage: TokenUsageMetrics(
                activeToolCount: activeToolCount,
                attachmentCount: storedAttachments.count
            ),
            turnID: turnID
        )
        activeTrace = initialTrace
        streamingMessageID = assistantMessage.id
        streamingTrace = initialTrace
        streamingDisplayText = ""

        ExecutionTraceBus.shared.setObserver { [weak self] busEvent in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.handleTraceBusEvent(busEvent)
                }
            }
        }
        SubagentProgressBus.shared.setObserver { [weak self] subEvent in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.handleSubagentProgressEvent(subEvent)
                }
            }
        }

        let threadID = thread.id
        WorkspaceContextBridge.shared.setActiveWorkspacePath(activeWorkspacePath)
        let resolvedCustom = resolveCustomProvider(for: selectedModelID, in: modelContext)
        let resolvedCoreAI = resolveCoreAIModel(for: selectedModelID, in: modelContext)
        let imagePayloads: [(label: String, cgImage: CGImage)] = storedAttachments.compactMap { att in
            guard att.isImage, let cg = att.cgImage else { return nil }
            return (att.filename, cg)
        }
        let documentContextBlocks: [String] = storedAttachments.compactMap(\.promptContextBlock)
        let shouldInjectWorkspaceContext: Bool = {
            guard let cwd = activeWorkspacePath, !cwd.isEmpty else { return false }
            return lastInjectedWorkspaceByThread[threadID] != cwd
        }()
        if shouldInjectWorkspaceContext, let cwd = activeWorkspacePath {
            lastInjectedWorkspaceByThread[threadID] = cwd
        }
        let workspacePathToInject = shouldInjectWorkspaceContext ? activeWorkspacePath : nil

        activeTurnEntries = []
        activeTask = Task { [weak self] in
            guard let self else { return }
            var finished = false
            defer {
                let totalMs = max(1, Int((Date().timeIntervalSince(startTime) * 1000).rounded()))
                // Guard runtime-level teardown by streamingMessageID so a late-finishing cancelled
                // task can NEVER clobber a newer turn that already started.
                if self.streamingMessageID == assistantMessage.id {
                    if var finalTrace = self.activeTrace {
                        finalTrace.totalDurationMs = totalMs
                        finalTrace.phaseLabel = ""
                        if finalTrace.reasoningDurationMs == nil, let rStart = self.reasoningStartedAt {
                            finalTrace.reasoningDurationMs = max(1, Int((Date().timeIntervalSince(rStart) * 1000).rounded()))
                        }
                        for idx in finalTrace.steps.indices where finalTrace.steps[idx].status == .running {
                            finalTrace.steps[idx].status = Task.isCancelled ? .denied : .completed
                            finalTrace.upsertTool(finalTrace.steps[idx])
                        }
                        let turnEditedFiles = EditCheckpointStore.endTurn(id: turnID)
                        finalTrace.turnID = turnID
                        finalTrace.editedFiles = turnEditedFiles
                        assistantMessage.executionTrace = finalTrace
                    } else {
                        _ = EditCheckpointStore.endTurn(id: turnID)
                    }
                    self.pendingLiveTraceFlushTask?.cancel()
                    self.pendingLiveTraceFlushTask = nil
                    if let latestTrace = self.activeTrace {
                        self.applyLiveTraceToUI(latestTrace)
                    }
                    if !self.streamingDisplayText.isEmpty && assistantMessage.content.isEmpty {
                        assistantMessage.content = self.streamingDisplayText
                    }
                    ExecutionTraceBus.shared.setObserver(nil)
                    SubagentProgressBus.shared.setObserver(nil)
                    self.isGenerating = false
                    if finished, let session = self.liveSessions[threadID]?.session {
                        self.saveTranscript(of: session, for: threadID, after: assistantMessage.id)
                        DispatchQueue.main.async { [weak self] in
                            self?.sendNextQueuedMessage(in: thread, modelContext: modelContext)
                        }
                    }
                    self.activeTurnEntries = []
                    self.activeStatusText = ""
                    self.activeAssistantMessage = nil
                    self.activeToolEventsByCallID = [:]
                    self.activeToolStartDates = [:]
                    self.activeTrace = nil
                    self.activeTurnID = nil
                    self.activeThreadID = nil
                    self.activeTurnStartTime = nil
                    self.streamingMessageID = nil
                    self.streamingTrace = nil
                    self.streamingDisplayText = ""
                    self.reasoningStartedAt = nil
                    self.reasoningStartDates = [:]
                    self.liveReasoningByCallID = [:]
                    self.liveReasoningStartByCallID = [:]
                    self.finalizedReasoningIDs = []
                    self.firstOutputTokenAt = nil
                }
                if assistantMessage.isStreaming {
                    assistantMessage.isStreaming = false
                    assistantMessage.latencyMs = totalMs
                }
                thread.updatedAt = Date()
                try? modelContext.save()
                SpotlightIndexService.shared.index(thread: thread)
            }

            do {
                let targetRoute: ActiveModelRoute

                if selectedModelID == "apple.private_cloud" {
                    guard Self.hasPrivateCloudEntitlement else {
                        assistantMessage.content = "Apple Private Cloud Compute requires the `com.apple.developer.private-cloud-compute` entitlement from Apple. Switch to On-Device or connect a provider in Settings → Providers."
                        return
                    }
                    let pcc = PrivateCloudComputeLanguageModel()
                    guard pcc.isAvailable else {
                        assistantMessage.content = "Apple Private Cloud Compute is currently unavailable on this Mac."
                        return
                    }
                    targetRoute = .privateCloud
                } else if selectedModelID.hasPrefix("coreai."), let coreAIRecord = resolvedCoreAI {
                    let coreAIModel = CoreAILanguageModel(
                        recordID: coreAIRecord.id,
                        modelName: coreAIRecord.name,
                        filePath: coreAIRecord.filePath,
                        securityBookmarkData: coreAIRecord.securityBookmarkData,
                        specializationBookmarkData: coreAIRecord.specializationBookmarkData,
                        computePreference: coreAIRecord.computePreference
                    )
                    targetRoute = .coreAI(coreAIModel)
                } else if selectedModelID.hasPrefix("custom."), let resolved = resolvedCustom {
                    let externalModel = ExternalLanguageModel(
                        kind: resolved.provider.kind,
                        providerName: resolved.provider.name,
                        baseURL: resolved.provider.baseURL,
                        modelID: resolved.modelID,
                        keychainAccount: resolved.provider.keychainAccount
                    )
                    targetRoute = .external(externalModel)
                } else {
                    guard self.isOnDeviceModelAvailable else {
                        assistantMessage.content = "Apple On-Device Foundation Model is unavailable (\(self.onDeviceAvailabilityLabel))."
                        return
                    }
                    if !imagePayloads.isEmpty && !self.isOnDeviceVisionSupported {
                        assistantMessage.content = "This Mac’s On-Device Apple Foundation Model doesn’t report vision support. Switch to a vision-capable provider (Claude, Gemini, GPT-4o, OpenRouter, or a local vision model) in the model selector to analyze images."
                        return
                    }
                    targetRoute = .onDevice
                }

                if var trace = self.activeTrace {
                    trace.modelLabel = targetRoute.displayLabel
                    if targetRoute.isOnDevice {
                        trace.phaseLabel = "Running on Apple Silicon…"
                        trace.networkCalls = [
                            NetworkCallMetrics(
                                host: "Apple Silicon",
                                path: "On-Device",
                                isOnDevice: true,
                                startedAt: startTime
                            )
                        ]
                    }
                    self.activeTrace = trace
                    self.publishLiveTrace(trace, immediate: true)
                }

                // Expose active route for isolated read-only subagents spawned during this turn
                ActiveRouteBridge.shared.setActiveRoute(targetRoute)

                // Single live macOS 27 LanguageModelSession per thread backed by AgentDynamicProfile
                let session = self.dynamicSession(
                    for: threadID,
                    route: targetRoute,
                    initialHistory: priorHistory
                )

                // Official FoundationModels guard: never invoke streamResponse concurrently.
                guard !session.isResponding else {
                    assistantMessage.content = "This conversation is still finishing the previous response."
                    return
                }

                // Build live workspace context (cwd + git snapshot only, zero repo pollution) off-MainActor
                // only on Turn 1 or when the user switches workspace folders mid-chat (keeps cache prefix intact).
                let workspaceContextBlock: String? = if let cwd = workspacePathToInject {
                    await CodingWorkspaceEngine.runOffCooperativePool {
                        WorkspaceContextLoader.buildContext(for: cwd)
                    }
                } else {
                    nil
                }
                var promptSections: [String] = []
                if let workspaceContextBlock, !workspaceContextBlock.isEmpty {
                    promptSections.append(workspaceContextBlock)
                }
                if !documentContextBlocks.isEmpty {
                    promptSections.append(documentContextBlocks.joined(separator: "\n\n"))
                }
                if !trimmed.isEmpty {
                    promptSections.append(trimmed)
                }
                let composedPromptText = promptSections.joined(separator: "\n\n")

                let stream: LanguageModelSession.ResponseStream<String>
                if imagePayloads.isEmpty {
                    stream = session.streamResponse(to: composedPromptText)
                } else {
                    stream = session.streamResponse {
                        if !composedPromptText.isEmpty {
                            composedPromptText
                        }
                        for item in imagePayloads {
                            Attachment(item.cgImage)
                                .label(item.label)
                        }
                    }
                }

                for try await partial in stream {
                    if Task.isCancelled { break }
                    self.activeTurnEntries = partial.transcriptEntries
                    let now = Date()

                    // 1. Sync orderedParts directly from macOS 27 Transcript.Entry in true chronological order
                    if var trace = self.activeTrace {
                        self.syncOrderedParts(
                            from: partial.transcriptEntries,
                            fallbackContent: partial.content,
                            into: &trace,
                            now: now,
                            turnStart: startTime
                        )

                        // Keep legacy reasoningText & duration synced for compatibility
                        let liveReasoning = Self.extractReasoningText(from: partial.transcriptEntries)
                        if !liveReasoning.isEmpty {
                            if self.reasoningStartedAt == nil {
                                self.reasoningStartedAt = now
                            }
                            trace.reasoningText = liveReasoning
                            if partial.content.isEmpty {
                                let elapsed = max(1, Int((now.timeIntervalSince(self.reasoningStartedAt ?? startTime) * 1000).rounded()))
                                trace.reasoningDurationMs = elapsed
                                trace.phaseLabel = "Thinking… \(String(format: "%.1fs", Double(elapsed) / 1000.0))"
                            }
                        }

                        // 2. Live Text Content + On-Device TTFB / Reasoning Completion
                        // Keep SwiftData @Model untouched during streaming (zero per-token dirty writes);
                        // final content persists once in defer when streaming completes.
                        if !partial.content.isEmpty {
                            if self.firstOutputTokenAt == nil {
                                self.firstOutputTokenAt = now
                                if let rStart = self.reasoningStartedAt, trace.reasoningDurationMs == nil || trace.phaseLabel.hasPrefix("Thinking") {
                                    trace.reasoningDurationMs = max(1, Int((now.timeIntervalSince(rStart) * 1000).rounded()))
                                }
                                if targetRoute.isOnDevice, !trace.networkCalls.isEmpty {
                                    trace.networkCalls[0].ttfbMs = max(1, Int((now.timeIntervalSince(startTime) * 1000).rounded()))
                                }
                            }
                        }

                        // 3. Live macOS 27 LanguageModelSession.Usage + Real Tokens/Second
                        let sdkUsage = partial.usage
                        var usage = trace.usage ?? TokenUsageMetrics(
                            activeToolCount: activeToolCount,
                            attachmentCount: storedAttachments.count
                        )
                        if sdkUsage.input.totalTokenCount > 0 {
                            usage.inputTokens = sdkUsage.input.totalTokenCount
                        }
                        if sdkUsage.input.cachedTokenCount > 0 {
                            usage.cachedInputTokens = sdkUsage.input.cachedTokenCount
                        }
                        let estimatedOut = max(sdkUsage.output.totalTokenCount, partial.content.count / 4)
                        usage.outputTokens = estimatedOut
                        if sdkUsage.output.reasoningTokenCount > 0 {
                            usage.reasoningTokens = sdkUsage.output.reasoningTokenCount
                        } else if !trace.reasoningText.isEmpty {
                            usage.reasoningTokens = max(1, trace.reasoningText.count / 4)
                        }
                        if let firstOut = self.firstOutputTokenAt, estimatedOut > 2 {
                            let dt = max(0.05, now.timeIntervalSince(firstOut))
                            let tps = Double(estimatedOut) / dt
                            usage.tokensPerSecond = tps
                            trace.phaseLabel = String(format: "Streaming · %.0f tok/s", tps)
                        }
                        trace.usage = usage
                        self.activeTrace = trace
                        self.publishLiveTrace(trace)
                    }
                }
                finished = !Task.isCancelled
            } catch is CancellationError {
                // After Stop, `stopGenerating` has already closed this session; a newer turn may own the thread.
                if self.streamingMessageID == assistantMessage.id {
                    self.suspendSession(for: threadID, after: assistantMessage.id)
                }
                if assistantMessage.content.isEmpty && self.streamingDisplayText.isEmpty {
                    assistantMessage.content = Self.interruptedTurnSummary(from: self.activeTrace ?? assistantMessage.executionTrace)
                }
            } catch {
                guard self.streamingMessageID == assistantMessage.id else { return }
                // Close the session without losing the work done before the failure.
                self.suspendSession(for: threadID, after: assistantMessage.id)
                self.lastErrorMessage = error.localizedDescription
                if let urlError = error as? URLError {
                    switch urlError.code {
                    case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                        assistantMessage.content = "No internet connection. Reconnect and try again."
                    case .timedOut:
                        assistantMessage.content = "Request timed out. Please try again."
                    default:
                        assistantMessage.content = "Error: \(urlError.localizedDescription)"
                    }
                } else {
                    assistantMessage.content = "Error: \(error.localizedDescription)"
                }
            }
        }
    }

    /// Synchronizes `trace.orderedParts` from macOS 27 `Transcript.Entry` as the single authoritative
    /// source of truth, preserving exact chronological interleaving of reasoning, tools, and text.
    private func syncOrderedParts(
        from entries: ArraySlice<Transcript.Entry>,
        fallbackContent: String,
        into trace: inout ExecutionTrace,
        now: Date,
        turnStart: Date
    ) {
        var sawResponseEntry = false
        let entryList = Array(entries)

        for (index, entry) in entryList.enumerated() {
            switch entry {
            case .reasoning(let reasoning):
                let text = Self.extractSegmentsText(reasoning.segments)
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                if self.reasoningStartedAt == nil {
                    self.reasoningStartedAt = now
                }
                if self.reasoningStartDates[reasoning.id] == nil {
                    self.reasoningStartDates[reasoning.id] = self.reasoningStartedAt ?? now
                }
                let hasSubsequentEntry = index < entryList.count - 1
                let durationMs: Int?
                if self.finalizedReasoningIDs.contains(reasoning.id) {
                    durationMs = nil
                } else {
                    let start = self.reasoningStartDates[reasoning.id] ?? turnStart
                    durationMs = max(1, Int((now.timeIntervalSince(start) * 1000).rounded()))
                    if hasSubsequentEntry {
                        self.finalizedReasoningIDs.insert(reasoning.id)
                    }
                }
                trace.reconcileReasoning(id: reasoning.id, text: text, durationMs: durationMs)

            case .toolCalls(let calls):
                for call in calls {
                    let argsJSON = call.arguments.jsonString
                    if let existingStep = trace.steps.first(where: { $0.id == call.id }) {
                        trace.upsertTool(existingStep)
                    } else {
                        let step = TraceStep(
                            id: call.id,
                            kind: .tool,
                            toolName: call.toolName,
                            title: AgentToolRegistry.displayTitle(for: call.toolName, argumentsJSON: argsJSON),
                            runningTitle: AgentToolRegistry.runningStatus(for: call.toolName, argumentsJSON: argsJSON),
                            detail: argsJSON,
                            startedAt: self.activeToolStartDates[call.id] ?? now,
                            status: .running
                        )
                        trace.steps.append(step)
                        trace.upsertTool(step)
                    }
                }

            case .toolOutput(let output):
                let preview = String(Self.extractSegmentsText(output.segments).prefix(400))
                if let idx = trace.steps.firstIndex(where: { $0.id == output.id }) {
                    trace.steps[idx].status = .completed
                    if trace.steps[idx].outputPreview == nil && !preview.isEmpty {
                        trace.steps[idx].outputPreview = preview
                    }
                    trace.upsertTool(trace.steps[idx])
                }

            case .response(let response):
                let text = Self.extractSegmentsText(response.segments)
                if !text.isEmpty {
                    sawResponseEntry = true
                    trace.orderedParts.removeAll {
                        if case .text(let id, _) = $0 { return id == "response-main" }
                        return false
                    }
                    trace.upsertText(id: response.id, text: text)
                }

            case .instructions, .prompt, .data:
                break

            @unknown default:
                break
            }
        }

        if !sawResponseEntry && !fallbackContent.isEmpty {
            trace.upsertText(id: "response-main", text: fallbackContent)
        }
    }

    private static func extractSegmentsText(_ segments: [Transcript.Segment]) -> String {
        segments.compactMap { seg -> String? in
            switch seg {
            case .text(let t): return t.content
            case .structure(let s): return s.content.jsonString
            case .attachment: return nil
            @unknown default: return nil
            }
        }.joined(separator: "\n")
    }

    private static func extractReasoningText(from entries: ArraySlice<Transcript.Entry>) -> String {
        var parts: [String] = []
        for entry in entries {
            if case .reasoning(let reasoning) = entry {
                let text = extractSegmentsText(reasoning.segments)
                if !text.isEmpty {
                    parts.append(text)
                }
            }
        }
        return parts.joined(separator: "\n\n")
    }

    private func dynamicSession(
        for threadID: UUID,
        route: ActiveModelRoute,
        initialHistory: [Transcript.Entry]
    ) -> LanguageModelSession {
        if let existing = liveSessions[threadID] {
            existing.profileState.updateRoute(route)
            existing.profileState.updateToolsEnabled(toolsEnabled)
            liveSessionOrder.removeAll { $0 == threadID }
            liveSessionOrder.append(threadID)
            activeProfileLabel = route.displayLabel
            return existing.session
        }

        let profileState = ThreadProfileState(initialRoute: route, toolsEnabled: toolsEnabled)
        let profile = AgentDynamicProfile(state: profileState) { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch event {
                case .profileActivated(let label):
                    self.activeProfileLabel = label
                case .promptStarted:
                    break
                case .reasoningReceived:
                    // Reasoning is synced strictly from `partial.transcriptEntries` (single source of truth)
                    // to preserve exact chronological order and prevent duplicate reasoning blocks.
                    break
                case .responseCompleted:
                    break
                case .historyWindowedForOnDevice(_, let kept):
                    if self.isGenerating {
                        self.activeStatusText = "On-Device (last \(kept) turns)…"
                    }
                case .toolCallStarted(let callID, let name, let argumentsJSON):
                    let runningLabel = AgentToolRegistry.runningStatus(for: name, argumentsJSON: argumentsJSON)
                    let completedLabel = AgentToolRegistry.displayTitle(for: name, argumentsJSON: argumentsJSON)
                    if self.isGenerating {
                        self.activeStatusText = runningLabel
                    }
                    let now = Date()
                    self.activeToolStartDates[callID] = now

                    if let msg = self.activeAssistantMessage {
                        let toolEvent = ToolExecutionEvent(
                            toolName: name,
                            summary: completedLabel,
                            status: .running,
                            message: msg
                        )
                        msg.toolEvents.append(toolEvent)
                        self.activeToolEventsByCallID[callID] = toolEvent
                    }

                    if var trace = self.activeTrace {
                        trace.phaseLabel = runningLabel
                        let step = TraceStep(
                            id: callID,
                            kind: .tool,
                            toolName: name,
                            title: completedLabel,
                            runningTitle: runningLabel,
                            detail: argumentsJSON,
                            startedAt: now,
                            status: .running
                        )
                        if let idx = trace.steps.firstIndex(where: { $0.id == callID }) {
                            trace.steps[idx] = step
                        } else {
                            trace.steps.append(step)
                        }
                        trace.upsertTool(step)
                        self.activeTrace = trace
                        self.publishLiveTrace(trace, immediate: true)
                    }

                case .toolCallCompleted(let callID, _, let outputPreview):
                    let elapsedMs: Int? = self.activeToolStartDates[callID].map {
                        max(1, Int((Date().timeIntervalSince($0) * 1000).rounded()))
                    }
                    if let toolEvent = self.activeToolEventsByCallID[callID] {
                        toolEvent.status = .completed
                    }
                    if var trace = self.activeTrace {
                        if let idx = trace.steps.firstIndex(where: { $0.id == callID }) {
                            trace.steps[idx].status = .completed
                            trace.steps[idx].durationMs = elapsedMs
                            trace.steps[idx].outputPreview = outputPreview
                            trace.upsertTool(trace.steps[idx])
                        }
                        trace.phaseLabel = "Streaming…"
                        self.activeTrace = trace
                        self.publishLiveTrace(trace, immediate: true)
                    }
                    if self.isGenerating {
                        self.activeStatusText = "Streaming…"
                    }
                }
            }
        }

        let session = LanguageModelSession(profile: profile, history: initialHistory)
        liveSessions[threadID] = LiveThreadSession(session: session, profileState: profileState)
        liveSessionOrder.removeAll { $0 == threadID }
        liveSessionOrder.append(threadID)
        while liveSessions.count > Self.maxCachedSessions,
              let oldestID = liveSessionOrder.first(where: { $0 != threadID && liveSessions[$0]?.session.isResponding != true }) {
            liveSessions.removeValue(forKey: oldestID)
            liveSessionOrder.removeAll { $0 == oldestID }
        }
        activeProfileLabel = route.displayLabel
        return session
    }

    func resolveModelRoute(
        for selectedModelID: String,
        in modelContext: ModelContext
    ) -> ActiveModelRoute? {
        if selectedModelID == "apple.private_cloud" {
            return Self.hasPrivateCloudEntitlement ? .privateCloud : nil
        }
        if selectedModelID.hasPrefix("coreai."),
           let coreAIRecord = resolveCoreAIModel(for: selectedModelID, in: modelContext) {
            return .coreAI(
                CoreAILanguageModel(
                    recordID: coreAIRecord.id,
                    modelName: coreAIRecord.name,
                    filePath: coreAIRecord.filePath,
                    securityBookmarkData: coreAIRecord.securityBookmarkData,
                    specializationBookmarkData: coreAIRecord.specializationBookmarkData,
                    computePreference: coreAIRecord.computePreference
                )
            )
        }
        if selectedModelID.hasPrefix("custom."),
           let resolved = resolveCustomProvider(for: selectedModelID, in: modelContext) {
            return .external(
                ExternalLanguageModel(
                    kind: resolved.provider.kind,
                    providerName: resolved.provider.name,
                    baseURL: resolved.provider.baseURL,
                    modelID: resolved.modelID,
                    keychainAccount: resolved.provider.keychainAccount
                )
            )
        }
        return .onDevice
    }

    private func resolveCoreAIModel(
        for selectedModelID: String,
        in modelContext: ModelContext
    ) -> LocalCoreAIModel? {
        guard selectedModelID.hasPrefix("coreai.") else { return nil }
        let uuidPart = String(selectedModelID.dropFirst(7))
        guard let targetID = UUID(uuidString: uuidPart) else { return nil }
        var descriptor = FetchDescriptor<LocalCoreAIModel>(
            predicate: #Predicate<LocalCoreAIModel> { $0.id == targetID }
        )
        descriptor.fetchLimit = 1
        return (try? modelContext.fetch(descriptor))?.first
    }

    private func buildHistoryEntries(from messages: [AgentMessage]) -> [Transcript.Entry] {
        // 1. Drop synthetic error/offline assistant placeholders (and their paired failed user turns)
        //    so reconnecting and retrying in the same thread sends a clean, valid history.
        var cleaned: [AgentMessage] = []
        for msg in messages {
            if msg.role == .assistant && Self.isSyntheticErrorPlaceholder(msg.content) {
                if cleaned.last?.role == .user {
                    cleaned.removeLast()
                }
                continue
            }
            if msg.role == .system { continue }
            cleaned.append(msg)
        }

        // 2. Drop leading non-user messages so history always starts on a valid user turn.
        while let first = cleaned.first, first.role != .user {
            cleaned.removeFirst()
        }

        // 3. Convert to Transcript.Entry while merging consecutive same-role turns so cold-started
        //    existing threads never violate provider alternating-role invariants.
        struct PendingEntry {
            let role: MessageRole
            var textParts: [String]
            var images: [(label: String, cgImage: CGImage)]
        }

        // Preserve compact prior-turn tool/edit context on the last 6 assistant messages with tool activity
        // so cold-starting a persisted thread after app restart remembers what files were edited/checked.
        let toolSummaryIndices: Set<Int> = {
            var indices: [Int] = []
            for (idx, msg) in cleaned.enumerated() where msg.role == .assistant {
                if let trace = msg.executionTrace, Self.priorTurnActionSummary(from: trace) != nil {
                    indices.append(idx)
                }
            }
            return Set(indices.suffix(6))
        }()

        var merged: [PendingEntry] = []
        for (idx, msg) in cleaned.enumerated() {
            let docBlocks = msg.attachments.compactMap(\.promptContextBlock)
            var bodyText: String = {
                if docBlocks.isEmpty { return msg.content }
                let joined = docBlocks.joined(separator: "\n\n")
                return msg.content.isEmpty ? joined : joined + "\n\n" + msg.content
            }()
            if toolSummaryIndices.contains(idx),
               let trace = msg.executionTrace,
               let summary = Self.priorTurnActionSummary(from: trace) {
                bodyText = bodyText.isEmpty ? summary : "\(summary)\n\(bodyText)"
            }
            let fullText = bodyText
            let trimmed = fullText.trimmingCharacters(in: .whitespacesAndNewlines)
            let imgs: [(label: String, cgImage: CGImage)] = msg.role == .user
                ? msg.attachments.compactMap { att in
                    guard att.isImage, let cg = att.cgImage else { return nil }
                    return (att.filename, cg)
                }
                : []
            guard !trimmed.isEmpty || !imgs.isEmpty else { continue }

            if var last = merged.last, last.role == msg.role {
                if !trimmed.isEmpty { last.textParts.append(fullText) }
                last.images.append(contentsOf: imgs)
                merged[merged.count - 1] = last
            } else {
                merged.append(PendingEntry(
                    role: msg.role,
                    textParts: trimmed.isEmpty ? [] : [fullText],
                    images: imgs
                ))
            }
        }

        return merged.compactMap { item in
            var segments: [Transcript.Segment] = []
            if !item.textParts.isEmpty {
                segments.append(.text(.init(content: item.textParts.joined(separator: "\n\n"))))
            }
            for img in item.images {
                segments.append(
                    .attachment(
                        .init(
                            content: .image(.init(img.cgImage)),
                            label: img.label
                        )
                    )
                )
            }
            guard !segments.isEmpty else { return nil }
            switch item.role {
            case .user:
                return .prompt(.init(segments: segments))
            case .assistant:
                return .response(.init(assetIDs: [], segments: segments))
            case .system:
                return nil
            }
        }
    }

    /// Builds a compact single-line summary of prior-turn edits and tool calls (capped at ~240 chars)
    /// for cold-start thread resume so restarting the app never erases recent coding actions.
    nonisolated static func priorTurnActionSummary(from trace: ExecutionTrace) -> String? {
        let uniqueEdited = NSOrderedSet(array: trace.editedFiles.map { ($0 as NSString).lastPathComponent })
            .compactMap { $0 as? String }
        let editedNames = Array(uniqueEdited.prefix(4))
        let doneSteps = trace.steps.filter { $0.status == .completed || $0.status == .denied }
        let stepTitles = doneSteps.prefix(5).map(\.title)
        guard !editedNames.isEmpty || !stepTitles.isEmpty else { return nil }
        var parts: [String] = []
        if !editedNames.isEmpty {
            let extra = uniqueEdited.count > editedNames.count ? " (+\(uniqueEdited.count - editedNames.count))" : ""
            parts.append("Edited: " + editedNames.joined(separator: ", ") + extra)
        }
        if !stepTitles.isEmpty {
            let extra = doneSteps.count > stepTitles.count ? " (+\(doneSteps.count - stepTitles.count) more)" : ""
            parts.append("Tools: " + stepTitles.joined(separator: "; ") + extra)
        }
        let combined = "[Prior turn actions — " + parts.joined(separator: " | ") + "]"
        if combined.count > 240 {
            return String(combined.prefix(237)) + "…]"
        }
        return combined
    }

    /// Builds a concise, factual summary when a tool-running turn is stopped mid-flight so the
    /// next turn preserves awareness of what was running/completed instead of dropping the turn.
    private static func interruptedTurnSummary(from trace: ExecutionTrace?) -> String {
        guard let trace, !trace.steps.isEmpty else {
            return "Generation stopped."
        }
        let interrupted = trace.steps.filter { $0.status == .running || $0.status == .denied }
        let completedCount = trace.steps.filter { $0.status == .completed }.count
        if !interrupted.isEmpty {
            let labels = interrupted.prefix(3).map { $0.title }.joined(separator: ", ")
            let suffix = interrupted.count > 3 ? " (+\(interrupted.count - 3) more)" : ""
            if completedCount > 0 {
                return "Stopped while running: \(labels)\(suffix) (\(completedCount) earlier step\(completedCount == 1 ? "" : "s") completed)."
            }
            return "Stopped while running: \(labels)\(suffix)."
        }
        if completedCount > 0 {
            return "Stopped after completing \(completedCount) step\(completedCount == 1 ? "" : "s")."
        }
        return "Generation stopped."
    }

    private static func isSyntheticErrorPlaceholder(_ content: String) -> Bool {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty
            || trimmed.hasPrefix("Error: ")
            || trimmed == "Generation stopped."
            || trimmed == "No internet connection. Reconnect and try again."
            || trimmed == "Request timed out. Please try again."
    }

    private func resolveCustomProvider(
        for selectedModelID: String,
        in modelContext: ModelContext
    ) -> (provider: CustomProvider, modelID: String)? {
        guard selectedModelID.hasPrefix("custom.") else { return nil }
        let remainder = String(selectedModelID.dropFirst(7))
        let parts = remainder.components(separatedBy: "::")
        guard let uuidPart = parts.first, let targetID = UUID(uuidString: uuidPart) else { return nil }

        var descriptor = FetchDescriptor<CustomProvider>(
            predicate: #Predicate<CustomProvider> { $0.id == targetID }
        )
        descriptor.fetchLimit = 1
        guard let provider = (try? modelContext.fetch(descriptor))?.first else {
            return nil
        }

        let explicitModel = parts.count > 1 ? parts[1] : provider.modelIdentifier
        let finalModel = explicitModel.isEmpty ? provider.modelIdentifier : explicitModel
        return (provider, finalModel)
    }
}


