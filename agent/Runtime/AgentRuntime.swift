//
//  AgentRuntime.swift
//  agent
//

import Foundation
import FoundationModels
import Observation
import SwiftData

// MARK: - Pending Approval (kept for future opt-in tools)

struct PendingToolApproval: Identifiable {
    let id = UUID()
    let toolName: String
    let detail: String
    let resolve: @MainActor (Bool) -> Void
}

// MARK: - Direct Foundation Models Runtime (Zero System Prompt)

@Observable
final class AgentRuntime {
    var isGenerating: Bool = false
    var activeStatusText: String = ""
    var pendingApproval: PendingToolApproval?
    var lastErrorMessage: String?

    private var activeTask: Task<Void, Never>?
    private var sessionsByThread: [UUID: LanguageModelSession] = [:]

    var modelAvailabilityLabel: String {
        switch SystemLanguageModel.default.availability {
        case .available:
            return "Apple Intelligence Ready"
        case .unavailable(.deviceNotEligible):
            return "Device Not Eligible"
        case .unavailable(.appleIntelligenceNotEnabled):
            return "Enable Apple Intelligence"
        case .unavailable(.modelNotReady):
            return "Model Downloading"
        case .unavailable:
            return "On-Device Unavailable"
        }
    }

    var isOnDeviceModelAvailable: Bool {
        if case .available = SystemLanguageModel.default.availability {
            return true
        }
        return false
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
        sessionsByThread.removeValue(forKey: threadID)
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

        let userMessage = AgentMessage(role: .user, content: trimmed, thread: thread)
        thread.messages.append(userMessage)
        thread.updatedAt = Date()

        let assistantMessage = AgentMessage(
            role: .assistant,
            content: "",
            isStreaming: true,
            profileName: thread.profile.title,
            thread: thread
        )
        thread.messages.append(assistantMessage)

        isGenerating = true
        activeStatusText = "Streaming…"

        let startTime = Date()
        let threadID = thread.id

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

            guard self.isOnDeviceModelAvailable else {
                assistantMessage.content = "Apple Foundation Model is currently unavailable (\(self.modelAvailabilityLabel)). Enable Apple Intelligence in System Settings to send prompts directly."
                return
            }

            do {
                let session = self.session(for: threadID)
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

    /// Creates a clean LanguageModelSession with zero system prompt and zero tools.
    private func session(for threadID: UUID) -> LanguageModelSession {
        if let existing = sessionsByThread[threadID] {
            return existing
        }
        let newSession = LanguageModelSession(model: .default)
        sessionsByThread[threadID] = newSession
        return newSession
    }
}
