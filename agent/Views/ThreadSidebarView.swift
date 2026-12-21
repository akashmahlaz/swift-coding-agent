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
    let onExportThread: (AgentThread) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.modelContext) private var modelContext
    @Environment(\.openSettings) private var openSettings
    @Environment(AgentRuntime.self) private var runtime
    @Environment(ChatGPTAuthService.self) private var authService
    @State private var renamingThreadID: UUID? = nil
    @State private var renameDraft: String = ""
    @State private var isAccountSheetPresented: Bool = false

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

    // PERMANENT UI RULE (NEVER VIOLATE):
    // NEVER add a header bar or toolbar inside the sidebar.
    // The sidebar open/close toggle belongs OUTSIDE the sidebar (top-left of the chat canvas).
    var body: some View {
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
        .background(colorScheme == .dark ? Color(red: 0.078, green: 0.082, blue: 0.098) : Color.clear)
        .scrollEdgeEffectStyle(.soft, for: .vertical)
        .searchable(text: $searchText, placement: .sidebar, prompt: "Search")
        .safeAreaInset(edge: .bottom, spacing: 0) {
            sidebarAccountFooter
        }
        .sheet(isPresented: $isAccountSheetPresented) {
            AccountSignInView()
        }
        .frame(minWidth: 232)
        .navigationSplitViewColumnWidth(min: 232, ideal: 260, max: 320)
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

    private var sidebarAccountFooter: some View {
        let displayName: String = {
            if let profile = authService.profile {
                return profile.name
            }
            let full = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
            return full.isEmpty ? "Sign In" : full
        }()

        let subtitle: String = {
            if let profile = authService.profile {
                return profile.hasPlanUsage ? "ChatGPT Plan" : "Connected"
            }
            return "Sign in with ChatGPT"
        }()

        return GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    isAccountSheetPresented = true
                } label: {
                    HStack(spacing: 9) {
                        UserAvatarBadge(profile: authService.profile, size: 26)

                        VStack(alignment: .leading, spacing: 1) {
                            Text(displayName)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(subtitle)
                                .font(.system(size: 10.5))
                                .foregroundStyle(authService.profile?.hasPlanUsage == true ? Color.green : Color.secondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)
                    }
                    .padding(.horizontal, 4)
                    .frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)
                .help(authService.isSignedIn ? "Manage ChatGPT Account" : "Sign in with ChatGPT")

                Button {
                    runtime.selectSettingsTab("general")
                    openSettings()
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.primary)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .help("Settings (⌘,)")
                .accessibilityLabel("Settings")
            }
        }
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
                onExportThread(thread)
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
