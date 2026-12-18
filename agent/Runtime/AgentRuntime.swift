//
//  AgentRuntime.swift
//  agent
//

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

// MARK: - Unified macOS 27 FoundationModels DynamicProfile Agent Runtime (Zero System Prompt)

@Observable
final class AgentRuntime {
    var isGenerating: Bool = false
    var activeStatusText: String = ""
    var activeProfileLabel: String = "On-Device"
    var pendingApproval: PendingToolApproval?
    var lastErrorMessage: String?

    /// Opt-in autonomous agent tools (OFF by default to preserve pure zero-prompt pass-through).
    var toolsEnabled: Bool = false {
        didSet {
            for live in liveSessions.values {
                live.profileState.updateToolsEnabled(toolsEnabled)
            }
        }
    }

    // Centered Settings Modal Sheet state
    var isSettingsPresented: Bool = false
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
    private var liveSessions: [UUID: LiveThreadSession] = [:]
    private var activeAssistantMessage: AgentMessage?
    private var activeToolEventsByCallID: [String: ToolExecutionEvent] = [:]

    init() {
        AgentToolApprovalBridge.shared.configure(runtime: self)
    }

    func openSettings(tab: String = "providers") {
        settingsSelectedTab = tab
        isSettingsPresented = true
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
        isGenerating = false
        activeStatusText = ""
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

        isGenerating = true
        activeAssistantMessage = assistantMessage
        activeToolEventsByCallID = [:]
        if storedAttachments.isEmpty {
            activeStatusText = "Streaming…"
        } else if storedAttachments.contains(where: { !$0.isImage }) {
            activeStatusText = "Reading attachments…"
        } else {
            activeStatusText = "Analyzing image…"
        }

        let startTime = Date()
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
                self.isGenerating = false
                self.activeStatusText = ""
                self.activeAssistantMessage = nil
                self.activeToolEventsByCallID = [:]
                assistantMessage.isStreaming = false
                assistantMessage.latencyMs = Int(Date().timeIntervalSince(startTime) * 1000)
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

                // Single live macOS 27 LanguageModelSession per thread backed by AgentDynamicProfile
                let session = self.dynamicSession(
                    for: threadID,
                    route: targetRoute,
                    initialHistory: priorHistory
                )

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
                    assistantMessage.content = partial.content
                }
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
                case .responseCompleted:
                    break
                case .historyWindowedForOnDevice(_, let kept):
                    if self.isGenerating {
                        self.activeStatusText = "On-Device (last \(kept) turns)…"
                    }
                case .toolCallStarted(let callID, let name):
                    if self.isGenerating {
                        self.activeStatusText = AgentToolRegistry.runningStatus(for: name)
                    }
                    if let msg = self.activeAssistantMessage {
                        let toolEvent = ToolExecutionEvent(
                            toolName: name,
                            summary: AgentToolRegistry.displayTitle(for: name),
                            status: .running,
                            message: msg
                        )
                        msg.toolEvents.append(toolEvent)
                        self.activeToolEventsByCallID[callID] = toolEvent
                    }
                case .toolCallCompleted(let callID, _):
                    if let toolEvent = self.activeToolEventsByCallID[callID] {
                        toolEvent.status = .completed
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
        let descriptor = FetchDescriptor<LocalCoreAIModel>()
        guard let all = try? modelContext.fetch(descriptor) else { return nil }
        return all.first(where: { $0.id == targetID })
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

        let descriptor = FetchDescriptor<CustomProvider>()
        guard let all = try? modelContext.fetch(descriptor),
              let provider = all.first(where: { $0.id == targetID }) else {
            return nil
        }

        let explicitModel = parts.count > 1 ? parts[1] : provider.modelIdentifier
        let finalModel = explicitModel.isEmpty ? provider.modelIdentifier : explicitModel
        return (provider, finalModel)
    }
}
