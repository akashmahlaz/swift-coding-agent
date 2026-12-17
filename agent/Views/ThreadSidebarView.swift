//
//  ThreadSidebarView.swift
//  agent
//

import Foundation
import SwiftData
import SwiftUI

struct ThreadSidebarView: View {
    let threads: [AgentThread]
    @Binding var selectedThread: AgentThread?
    @Binding var searchText: String
    let onNewThread: () -> Void
    let onDeleteThread: (AgentThread) -> Void

    private var filteredThreads: [AgentThread] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return threads }
        return threads.filter { thread in
            thread.title.localizedCaseInsensitiveContains(query) ||
            thread.messages.contains { $0.content.localizedCaseInsensitiveContains(query) }
        }
    }

    private var pinnedThreads: [AgentThread] {
        filteredThreads.filter(\.isPinned)
    }

    private var recentThreads: [AgentThread] {
        filteredThreads.filter { !$0.isPinned }
    }

    var body: some View {
        List(selection: $selectedThread) {
            if !pinnedThreads.isEmpty {
                Section("Pinned") {
                    ForEach(pinnedThreads) { thread in
                        ThreadSidebarRow(thread: thread)
                            .tag(thread)
                            .contextMenu { threadContextMenu(for: thread) }
                    }
                }
            }

            Section(pinnedThreads.isEmpty ? "Conversations" : "Recent") {
                if recentThreads.isEmpty && pinnedThreads.isEmpty {
                    ContentUnavailableView {
                        Label("No Conversations", systemImage: "bubble.left.and.text.bubble.right")
                    } description: {
                        Text("Start a new thread to work with your macOS 27 agent.")
                    } actions: {
                        Button("New Conversation", action: onNewThread)
                            .buttonStyle(.glass)
                    }
                    .listRowSeparator(.hidden)
                } else {
                    ForEach(recentThreads) { thread in
                        ThreadSidebarRow(thread: thread)
                            .tag(thread)
                            .contextMenu { threadContextMenu(for: thread) }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .searchable(text: $searchText, placement: .sidebar, prompt: "Search threads")
        .navigationSplitViewColumnWidth(min: 220, ideal: 256, max: 320)
    }

    @ViewBuilder
    private func threadContextMenu(for thread: AgentThread) -> some View {
        Button {
            withAnimation(.snappy) {
                thread.isPinned.toggle()
            }
        } label: {
            Label(
                thread.isPinned ? "Unpin" : "Pin",
                systemImage: thread.isPinned ? "pin.slash" : "pin"
            )
        }

        Divider()

        Button(role: .destructive) {
            onDeleteThread(thread)
        } label: {
            Label("Delete Conversation", systemImage: "trash")
        }
    }
}

private struct ThreadSidebarRow: View {
    let thread: AgentThread

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: thread.profile.systemImage)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.tint)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                Text(thread.title)
                    .font(.body)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    Text(thread.profile.title)
                    Text("·")
                    Text(thread.updatedAt, format: .relative(presentation: .named))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
        }
        .padding(.vertical, 3)
    }
}
