//
//  AgentRuntime.swift
//  agent
//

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

// MARK: - Unified macOS 27 FoundationModels Agent Runtime (Zero System Prompt)

@Observable
final class AgentRuntime {
    var isGenerating: Bool = false
    var activeStatusText: String = ""
    var pendingApproval: PendingToolApproval?
    var lastErrorMessage: String?

    // Centered Settings Modal Sheet state
    var isSettingsPresented: Bool = false
    var settingsSelectedTab: String = "providers"

    private var activeTask: Task<Void, Never>?
    private var sessionsByKey: [String: LanguageModelSession] = [:]

    func openSettings(tab: String = "providers") {
        settingsSelectedTab = tab
        isSettingsPresented = true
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

    func resetSession(for threadID: UUID) {
        let prefix = "\(threadID.uuidString)::"
        sessionsByKey = sessionsByKey.filter { !$0.key.hasPrefix(prefix) }
    }

    func send(
        prompt: String,
        in thread: AgentThread,
        modelContext: ModelContext
    ) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isGenerating else { return }

        lastErrorMessage = nil

        if thread.messages.isEmpty || thread.title == "New Conversation" {
            let cleanTitle = trimmed
                .replacingOccurrences(of: "\n", with: " ")
                .prefix(44)
            thread.title = String(cleanTitle) + (trimmed.count > 44 ? "…" : "")
        }

        // Capture prior turns BEFORE appending the new message so mid-conversation model
        // switches inherit full FoundationModels Transcript continuity.
        let priorTranscript = buildTranscript(from: thread.sortedMessages)

        let userMessage = AgentMessage(role: .user, content: trimmed, thread: thread)
        thread.messages.append(userMessage)
        thread.updatedAt = Date()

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
        activeStatusText = "Streaming…"

        let startTime = Date()
        let threadID = thread.id
        let resolvedCustom = resolveCustomProvider(for: selectedModelID, in: modelContext)

        activeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isGenerating = false
                self.activeStatusText = ""
                assistantMessage.isStreaming = false
                assistantMessage.latencyMs = Int(Date().timeIntervalSince(startTime) * 1000)
                thread.updatedAt = Date()
                try? modelContext.save()
            }

            do {
                let session: LanguageModelSession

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
                    session = self.unifiedSession(
                        for: threadID,
                        modelID: selectedModelID,
                        transcript: priorTranscript
                    ) {
                        LanguageModelSession(model: pcc, transcript: priorTranscript)
                    }
                } else if selectedModelID.hasPrefix("custom."), let resolved = resolvedCustom {
                    let externalModel = ExternalLanguageModel(
                        kind: resolved.provider.kind,
                        providerName: resolved.provider.name,
                        baseURL: resolved.provider.baseURL,
                        modelID: resolved.modelID,
                        keychainAccount: resolved.provider.keychainAccount
                    )
                    session = self.unifiedSession(
                        for: threadID,
                        modelID: selectedModelID,
                        transcript: priorTranscript
                    ) {
                        LanguageModelSession(model: externalModel, transcript: priorTranscript)
                    }
                } else {
                    guard self.isOnDeviceModelAvailable else {
                        assistantMessage.content = "Apple On-Device Foundation Model is unavailable (\(self.onDeviceAvailabilityLabel))."
                        return
                    }
                    session = self.unifiedSession(
                        for: threadID,
                        modelID: "apple.on_device",
                        transcript: priorTranscript
                    ) {
                        LanguageModelSession(model: SystemLanguageModel.default, transcript: priorTranscript)
                    }
                }

                // Single unified macOS 27 LanguageModelSession streaming path for ALL providers
                let stream = session.streamResponse(to: trimmed)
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

    private func unifiedSession(
        for threadID: UUID,
        modelID: String,
        transcript: Transcript,
        makeSession: () -> LanguageModelSession
    ) -> LanguageModelSession {
        let key = "\(threadID.uuidString)::\(modelID)"
        if let existing = sessionsByKey[key] {
            return existing
        }
        let created = makeSession()
        sessionsByKey[key] = created
        return created
    }

    private func buildTranscript(from messages: [AgentMessage]) -> Transcript {
        let entries: [Transcript.Entry] = messages.compactMap { msg in
            guard !msg.content.isEmpty else { return nil }
            let segment = Transcript.Segment.text(.init(content: msg.content))
            switch msg.role {
            case .user:
                return .prompt(.init(segments: [segment]))
            case .assistant:
                return .response(.init(assetIDs: [], segments: [segment]))
            case .system:
                return nil
            }
        }
        return Transcript(entries: entries)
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
