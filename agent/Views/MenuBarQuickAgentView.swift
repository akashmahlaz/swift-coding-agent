//
//  MenuBarQuickAgentView.swift
//  agent
//

import Foundation
import SwiftData
import SwiftUI

struct MenuBarQuickAgentView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.openWindow) private var openWindow
    @Environment(AgentRuntime.self) private var runtime
    @Query(sort: \AgentThread.updatedAt, order: .reverse) private var threads: [AgentThread]

    @State private var quickPrompt: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Agent", systemImage: "sparkles")
                    .font(.headline)
                Spacer()
                Text(runtime.modelAvailabilityLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                TextField("Quick prompt…", text: $quickPrompt)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(runQuickPrompt)

                Button(action: runQuickPrompt) {
                    Image(systemName: "arrow.up")
                }
                .buttonStyle(.glassProminent)
                .disabled(quickPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || runtime.isGenerating)
            }

            if let latest = threads.first {
                Divider()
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

            Divider()

            HStack {
                Button("Open Main Window") {
                    openWindow(id: "main-agent-window")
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
        .frame(width: 320)
    }

    private func runQuickPrompt() {
        let trimmed = quickPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let targetThread: AgentThread
        if let existing = threads.first {
            targetThread = existing
        } else {
            let created = AgentThread()
            modelContext.insert(created)
            targetThread = created
        }

        quickPrompt = ""
        runtime.send(prompt: trimmed, in: targetThread, modelContext: modelContext)
        openWindow(id: "main-agent-window")
    }
}
