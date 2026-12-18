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

    @Environment(\.modelContext) private var modelContext
    @Environment(AgentRuntime.self) private var runtime
    @State private var isHoveringSettings: Bool = false
    @State private var renamingThreadID: UUID? = nil
    @State private var renameDraft: String = ""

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
        VStack(spacing: 0) {
            // Substantial, clean sidebar search bar
            sidebarSearchField
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 6)

            List(selection: $selectedThread) {
                if !pinnedThreads.isEmpty {
                    Section("Pinned") {
                        ForEach(pinnedThreads) { thread in
                            sidebarRow(for: thread)
                        }
                    }
                }

                Section(pinnedThreads.isEmpty ? "Conversations" : "Recent") {
                    if recentThreads.isEmpty && pinnedThreads.isEmpty {
                        ContentUnavailableView {
                            Label("No Conversations", systemImage: "bubble.left.and.text.bubble.right")
                        } description: {
                            Text("Start a new conversation to begin.")
                        } actions: {
                            Button("New Conversation", action: onNewThread)
                                .buttonStyle(.glass)
                        }
                        .listRowSeparator(.hidden)
                    } else {
                        ForEach(recentThreads) { thread in
                            sidebarRow(for: thread)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .scrollEdgeEffectStyle(.soft, for: .vertical)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            sidebarSettingsFooter
        }
        .navigationSplitViewColumnWidth(min: 224, ideal: 256, max: 320)
    }

    private func sidebarRow(for thread: AgentThread) -> some View {
        ThreadSidebarRow(
            thread: thread,
            isRenaming: renamingThreadID == thread.id,
            renameDraft: $renameDraft,
            onBeginRename: { beginRename(thread) },
            onCommitRename: { commitRename(for: thread) },
            onCancelRename: { cancelRename() }
        )
        .tag(thread)
        .contextMenu { threadContextMenu(for: thread) }
    }

    private func beginRename(_ thread: AgentThread) {
        renameDraft = thread.title
        renamingThreadID = thread.id
    }

    private func commitRename(for thread: AgentThread) {
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            thread.title = trimmed
            try? modelContext.save()
            SpotlightIndexService.shared.index(thread: thread)
        }
        renamingThreadID = nil
    }

    private func cancelRename() {
        renamingThreadID = nil
    }

    private var sidebarSearchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.secondary)

            TextField("Search", text: $searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5))

            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12.5))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 13)
        .frame(height: 36)
        .glassEffect(.regular.interactive(), in: Capsule())
    }

    private var sidebarSettingsFooter: some View {
        Button {
            runtime.openSettings(tab: "general")
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "gearshape")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 18)

                Text("Settings")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(.primary)

                Spacer()

                Text("⌘,")
                    .font(.system(size: 11.5, weight: .regular))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .frame(height: 36)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Capsule())
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func threadContextMenu(for thread: AgentThread) -> some View {
        Button {
            beginRename(thread)
        } label: {
            Label("Rename", systemImage: "pencil")
        }

        Button {
            withAnimation(.snappy) {
                thread.isPinned.toggle()
                try? modelContext.save()
                SpotlightIndexService.shared.index(thread: thread)
            }
        } label: {
            Label(
                thread.isPinned ? "Unpin" : "Pin",
                systemImage: thread.isPinned ? "pin.slash" : "pin"
            )
        }

        if !thread.messages.isEmpty {
            Divider()

            Button {
                ConversationExportService.exportMarkdown(for: thread)
            } label: {
                Label("Export Markdown…", systemImage: "square.and.arrow.up")
            }

            Button {
                ConversationExportService.copyMarkdown(for: thread)
            } label: {
                Label("Copy as Markdown", systemImage: "doc.on.doc")
            }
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
    let isRenaming: Bool
    @Binding var renameDraft: String
    let onBeginRename: () -> Void
    let onCommitRename: () -> Void
    let onCancelRename: () -> Void

    @FocusState private var isRenameFieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2.5) {
            HStack(spacing: 5) {
                if isRenaming {
                    TextField("Conversation title", text: $renameDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13.5, weight: .regular))
                        .focused($isRenameFieldFocused)
                        .onSubmit(onCommitRename)
                        .onExitCommand(perform: onCancelRename)
                        .onAppear {
                            isRenameFieldFocused = true
                        }
                        .onChange(of: isRenameFieldFocused) { _, focused in
                            if !focused && isRenaming {
                                onCommitRename()
                            }
                        }
                } else {
                    Text(thread.title)
                        .font(.system(size: 13.5, weight: .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .onTapGesture(count: 2) {
                            onBeginRename()
                        }
                }

                if thread.isPinned {
                    Spacer(minLength: 4)
                    Image(systemName: "pin.fill")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.tertiary)
                }
            }

            Text(thread.updatedAt, format: .relative(presentation: .named))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.vertical, 3)
    }
}
