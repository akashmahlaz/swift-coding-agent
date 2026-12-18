//
//  MenuBarQuickAgentView.swift
//  agent
//

import AppKit
import Foundation
import SwiftData
import SwiftUI

struct MenuBarQuickAgentView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.openWindow) private var openWindow
    @Environment(AgentRuntime.self) private var runtime
    @Query(sort: \AgentThread.updatedAt, order: .reverse) private var threads: [AgentThread]
    @AppStorage("defaultNewThreadModelID") private var defaultModelID: String = "apple.on_device"

    @State private var quickPrompt: String = ""

    private var canSend: Bool {
        !quickPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !runtime.isGenerating
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Agent", systemImage: "apple.logo")
                    .font(.headline)
                Spacer()
                Text(runtime.modelAvailabilityLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    TextField("Quick prompt…", text: $quickPrompt)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .onSubmit(runQuickPrompt)
                }
                .padding(.horizontal, 12)
                .frame(height: 34)
                .glassEffect(.regular.interactive(), in: Capsule())

                Button(action: runQuickPrompt) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(canSend ? .white : .secondary)
                        .frame(width: 32, height: 32)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(canSend ? .regular.tint(.accentColor).interactive() : .regular, in: Circle())
                .disabled(!canSend)
            }

            if let latest = threads.first {
                Divider().opacity(0.45)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Latest Thread")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(latest.title)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    if let lastReply = latest.sortedMessages.last(where: { $0.role == .assistant }) {
                        Text(lastReply.content)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            }

            Divider().opacity(0.45)

            HStack {
                Button("Open Main Window") {
                    openWindow(id: "main-agent-window")
                    NSApp.activate()
                }
                .buttonStyle(.glass)

                Spacer()

                Button("Quit") {
                    NSApplication.shared.terminate(nil)
                }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 332)
    }

    private func runQuickPrompt() {
        let trimmed = quickPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let targetThread: AgentThread
        if let existing = threads.first {
            targetThread = existing
        } else {
            let created = AgentThread()
            created.selectedModelID = defaultModelID
            created.profile = (defaultModelID == "apple.private_cloud") ? .privateCloud : .onDevice
            modelContext.insert(created)
            targetThread = created
        }

        quickPrompt = ""
        runtime.requestOpenThread(id: targetThread.id)
        runtime.send(prompt: trimmed, in: targetThread, modelContext: modelContext)
        openWindow(id: "main-agent-window")
        NSApp.activate()
    }
}
