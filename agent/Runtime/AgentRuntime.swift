//
//  AgentRuntime.swift
//  agent
//

import AppKit
import CoreGraphics
import Foundation
import FoundationModels
import Observation
import QuartzCore
import Security
import SwiftData

// MARK: - Pending Approval

struct PendingToolApproval: Identifiable {
    let id = UUID()
    let toolName: String
    let detail: String
    let resolve: @MainActor (Bool) -> Void
}

// MARK: - Unified macOS 27 FoundationModels DynamicProfile Agent Runtime (Zero System Prompt)

@Observable
final class AgentRuntime {
    var isGenerating: Bool = false
    var activeStatusText: String = ""
    var activeProfileLabel: String = "On-Device"
    var pendingApproval: PendingToolApproval?
    var lastErrorMessage: String?

    /// In-memory 60fps smoothed streaming state (zero SwiftData JSON encode/decode per token).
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

    private struct LiveThreadSession {
        let session: LanguageModelSession
        let profileState: ThreadProfileState
    }

    private var activeTask: Task<Void, Never>?
    private var displayLinkDriver: DisplayLinkDriver?
    private var smootherDrainContinuation: CheckedContinuation<Void, Never>?
    private var liveSessions: [UUID: LiveThreadSession] = [:]
    private var activeAssistantMessage: AgentMessage?
    private var activeToolEventsByCallID: [String: ToolExecutionEvent] = [:]
    private var activeToolStartDates: [String: Date] = [:]
    private var activeTrace: ExecutionTrace?
    private var displayedCharCounts: [String: Int] = [:]
    private var streamFinishedReceiving: Bool = false
    private var reasoningStartedAt: Date?
    private var reasoningStartDates: [String: Date] = [:]
    private var finalizedReasoningIDs: Set<String> = []
    private var firstOutputTokenAt: Date?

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
        stopSmootherLoop()
        isGenerating = false
        activeStatusText = ""
        ExecutionTraceBus.shared.setObserver(nil)
        if let pending = pendingApproval {
            pending.resolve(false)
            pendingApproval = nil
        }
    }

    /// Tears down a thread's live session (used only when deleting a thread).
    func resetSession(for threadID: UUID) {
        liveSessions.removeValue(forKey: threadID)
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
            ? buildHistoryEntries(from: thread.sortedMessages)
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
        guard (!trimmed.isEmpty || !attachments.isEmpty), !isGenerating else { return }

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

    /// Native display-refresh-synced adaptive smoother (`CADisplayLink`, 60Hz/120Hz ProMotion).
    /// Smooths bursty SSE chunks in-memory with zero SwiftData JSON thrashing per token.
    private func startSmootherLoop() {
        stopSmootherLoop()
        let driver = DisplayLinkDriver { [weak self] in
            guard let self else { return }
            let caughtUp = self.advanceSmootherFrame()
            if caughtUp && self.streamFinishedReceiving {
                self.stopSmootherLoop()
            }
        }
        if driver.start() {
            displayLinkDriver = driver
        }
    }

    private func stopSmootherLoop() {
        displayLinkDriver?.stop()
        displayLinkDriver = nil
        if let continuation = smootherDrainContinuation {
            smootherDrainContinuation = nil
            continuation.resume()
        }
    }

    private func awaitSmootherDrain() async {
        guard displayLinkDriver != nil else {
            while !advanceSmootherFrame() {}
            return
        }
        if advanceSmootherFrame() {
            stopSmootherLoop()
            return
        }
        await withCheckedContinuation { continuation in
            smootherDrainContinuation = continuation
        }
    }

    /// Advances displayed reasoning & response characters by one 60fps adaptive batch.
    /// Returns `true` when every part in `activeTrace.orderedParts` has been fully revealed.
    private func advanceSmootherFrame() -> Bool {
        guard let rawTrace = self.activeTrace else { return true }
        var visibleTrace = rawTrace
        var visibleParts: [OrderedStreamPart] = []
        var allCaughtUp = true
        var drainingTextOrReasoning = false

        for part in rawTrace.orderedParts {
            switch part {
            case .tool:
                visibleParts.append(part)

            case .reasoning(let id, let fullText, let durationMs):
                if drainingTextOrReasoning {
                    allCaughtUp = false
                    continue
                }
                let key = part.id
                let total = fullText.count
                let current = self.displayedCharCounts[key] ?? 0
                if current < total {
                    let batch = Self.adaptiveBatchSize(remaining: total - current, finishing: self.streamFinishedReceiving)
                    let next = min(total, current + batch)
                    self.displayedCharCounts[key] = next
                    visibleParts.append(.reasoning(id: id, text: String(fullText.prefix(next)), durationMs: durationMs))
                    if next < total {
                        allCaughtUp = false
                        drainingTextOrReasoning = true
                    }
                } else {
                    visibleParts.append(part)
                }

            case .text(let id, let fullText):
                if drainingTextOrReasoning {
                    allCaughtUp = false
                    continue
                }
                let key = part.id
                let total = fullText.count
                let current = self.displayedCharCounts[key] ?? 0
                if current < total {
                    let batch = Self.adaptiveBatchSize(remaining: total - current, finishing: self.streamFinishedReceiving)
                    let next = min(total, current + batch)
                    self.displayedCharCounts[key] = next
                    visibleParts.append(.text(id: id, text: String(fullText.prefix(next))))
                    if next < total {
                        allCaughtUp = false
                        drainingTextOrReasoning = true
                    }
                } else {
                    visibleParts.append(part)
                }
            }
        }

        visibleTrace.orderedParts = visibleParts
        let visibleText = visibleParts.compactMap { part -> String? in
            if case .text(_, let t) = part { return t }
            return nil
        }.joined(separator: "\n\n")

        self.streamingTrace = visibleTrace
        self.streamingDisplayText = visibleText
        return allCaughtUp
    }

    private static func adaptiveBatchSize(remaining: Int, finishing: Bool) -> Int {
        if finishing {
            if remaining > 200 { return max(20, Int(ceil(Double(remaining) / 3.0))) }
            if remaining > 50 { return max(12, Int(ceil(Double(remaining) / 2.0))) }
            return max(6, remaining)
        }
        // Match MUVX TypewriterBuffer adaptive curve so streaming feels crisp & responsive
        if remaining > 200 { return Int(ceil(Double(remaining) / 5.0)) }
        if remaining > 50 { return Int(ceil(Double(remaining) / 3.0)) }
        if remaining > 24 { return 5 }
        return 3
    }

    private func handleTraceBusEvent(_ event: ExecutionTraceBusEvent) {
        guard var trace = activeTrace else { return }
        switch event {
        case .networkCallStarted(let id, let host, let path):
            trace.phaseLabel = "Connecting to \(host)…"
            activeStatusText = "Connecting to \(host)…"
            let pending = NetworkCallMetrics(id: id, host: host, path: path, isOnDevice: false)
            trace.networkCalls.append(pending)

        case .networkConnected(let metrics):
            if let idx = trace.networkCalls.firstIndex(where: { $0.id == metrics.id }) {
                trace.networkCalls[idx] = metrics
            } else {
                trace.networkCalls.append(metrics)
            }
            let ttfbLabel = metrics.ttfbMs.map { " · \($0) ms" } ?? ""
            trace.phaseLabel = "Connected to \(metrics.host)\(ttfbLabel)"
            activeStatusText = trace.phaseLabel

        case .networkMetricsCompleted(let metrics):
            if let idx = trace.networkCalls.firstIndex(where: { $0.id == metrics.id }) {
                trace.networkCalls[idx] = metrics
            } else {
                trace.networkCalls.append(metrics)
            }
        }
        activeTrace = trace
        persistActiveTrace()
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
            ? buildHistoryEntries(from: priorMessages)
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
        let activeToolCount = toolsEnabled ? AgentToolRegistry.defaultTools.count : 0

        isGenerating = true
        activeAssistantMessage = assistantMessage
        activeToolEventsByCallID = [:]
        activeToolStartDates = [:]
        displayedCharCounts = [:]
        streamFinishedReceiving = false
        reasoningStartedAt = nil
        reasoningStartDates = [:]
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
            )
        )
        activeTrace = initialTrace
        streamingMessageID = assistantMessage.id
        streamingTrace = initialTrace
        streamingDisplayText = ""
        startSmootherLoop()

        ExecutionTraceBus.shared.setObserver { [weak self] busEvent in
            Task { @MainActor [weak self] in
                self?.handleTraceBusEvent(busEvent)
            }
        }

        let threadID = thread.id
        let resolvedCustom = resolveCustomProvider(for: selectedModelID, in: modelContext)
        let resolvedCoreAI = resolveCoreAIModel(for: selectedModelID, in: modelContext)
        let imagePayloads: [(label: String, cgImage: CGImage)] = storedAttachments.compactMap { att in
            guard att.isImage, let cg = att.cgImage else { return nil }
            return (att.filename, cg)
        }
        let documentContextBlocks: [String] = storedAttachments.compactMap(\.promptContextBlock)
        let composedPromptText: String = {
            if documentContextBlocks.isEmpty { return trimmed }
            let filesSection = documentContextBlocks.joined(separator: "\n\n")
            if trimmed.isEmpty { return filesSection }
            return filesSection + "\n\n" + trimmed
        }()

        activeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.stopSmootherLoop()
                let totalMs = max(1, Int((Date().timeIntervalSince(startTime) * 1000).rounded()))
                if var finalTrace = self.activeTrace {
                    finalTrace.totalDurationMs = totalMs
                    finalTrace.phaseLabel = ""
                    if finalTrace.reasoningDurationMs == nil, let rStart = self.reasoningStartedAt {
                        finalTrace.reasoningDurationMs = max(1, Int((Date().timeIntervalSince(rStart) * 1000).rounded()))
                    }
                    for idx in finalTrace.steps.indices where finalTrace.steps[idx].status == .running {
                        finalTrace.steps[idx].status = .completed
                        finalTrace.upsertTool(finalTrace.steps[idx])
                    }
                    assistantMessage.executionTrace = finalTrace
                }
                ExecutionTraceBus.shared.setObserver(nil)
                self.isGenerating = false
                self.activeStatusText = ""
                self.activeAssistantMessage = nil
                self.activeToolEventsByCallID = [:]
                self.activeToolStartDates = [:]
                self.activeTrace = nil
                self.streamingMessageID = nil
                self.streamingTrace = nil
                self.streamingDisplayText = ""
                self.displayedCharCounts = [:]
                self.streamFinishedReceiving = false
                self.reasoningStartedAt = nil
                self.reasoningStartDates = [:]
                self.finalizedReasoningIDs = []
                self.firstOutputTokenAt = nil
                assistantMessage.isStreaming = false
                assistantMessage.latencyMs = totalMs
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
                    self.persistActiveTrace()
                }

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
                                self.activeStatusText = trace.phaseLabel
                            }
                        }

                        // 2. Live Text Content + On-Device TTFB / Reasoning Completion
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
                            assistantMessage.content = partial.content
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
                            self.activeStatusText = trace.phaseLabel
                        }
                        trace.usage = usage
                        self.activeTrace = trace
                    }
                }

                // Let the display-synced smoother finish gliding any remaining buffered burst cleanly
                self.streamFinishedReceiving = true
                await self.awaitSmootherDrain()
            } catch is CancellationError {
                if assistantMessage.content.isEmpty {
                    assistantMessage.content = "Generation stopped."
                }
            } catch {
                self.lastErrorMessage = error.localizedDescription
                assistantMessage.content = "Error: \(error.localizedDescription)"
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
                    self.reasoningStartDates[reasoning.id] = now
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
                trace.upsertReasoning(id: reasoning.id, text: text, durationMs: durationMs)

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
                        self.persistActiveTrace()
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
                        self.persistActiveTrace()
                    }
                    if self.isGenerating {
                        self.activeStatusText = "Streaming…"
                    }
                }
            }
        }

        let session = LanguageModelSession(profile: profile, history: initialHistory)
        liveSessions[threadID] = LiveThreadSession(session: session, profileState: profileState)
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
        messages.compactMap { msg in
            var segments: [Transcript.Segment] = []
            let docBlocks = msg.attachments.compactMap(\.promptContextBlock)
            let fullText: String = {
                if docBlocks.isEmpty { return msg.content }
                let joined = docBlocks.joined(separator: "\n\n")
                return msg.content.isEmpty ? joined : joined + "\n\n" + msg.content
            }()
            if !fullText.isEmpty {
                segments.append(.text(.init(content: fullText)))
            }
            for att in msg.attachments where att.isImage {
                if let cgImage = att.cgImage {
                    segments.append(
                        .attachment(
                            .init(
                                content: .image(.init(cgImage)),
                                label: att.filename
                            )
                        )
                    )
                }
            }
            guard !segments.isEmpty else { return nil }
            switch msg.role {
            case .user:
                return .prompt(.init(segments: segments))
            case .assistant:
                return .response(.init(assetIDs: [], segments: segments))
            case .system:
                return nil
            }
        }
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

// MARK: - Native Display-Refresh-Synced CADisplayLink Driver (60Hz / 120Hz ProMotion)

@MainActor
private final class DisplayLinkDriver: NSObject {
    private var displayLink: CADisplayLink?
    private let onFrame: @MainActor () -> Void

    init(onFrame: @escaping @MainActor () -> Void) {
        self.onFrame = onFrame
        super.init()
    }

    @discardableResult
    func start() -> Bool {
        stop()
        let link = NSApp.keyWindow?.displayLink(target: self, selector: #selector(handleDisplayLink(_:)))
            ?? NSScreen.main?.displayLink(target: self, selector: #selector(handleDisplayLink(_:)))
        guard let link else { return false }
        link.add(to: .main, forMode: .common)
        self.displayLink = link
        return true
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func handleDisplayLink(_ sender: CADisplayLink) {
        onFrame()
    }
}
