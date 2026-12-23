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
    @Environment(WorkspaceEditorStore.self) private var editorStore

    @State private var renamingThreadID: UUID? = nil
    @State private var renameDraft: String = ""
    @State private var isAccountSheetPresented: Bool = false
    @State private var lastGeneratingThreadID: UUID? = nil
    @State private var unreadCompletedThreadIDs: Set<UUID> = []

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
    // The sidebar open/close toggle belongs OUTSIDE the sidebar (top-left of the detail canvas).
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Spacer(minLength: 72)
                sidebarModeSwitcher
                    .frame(width: 146)
                Spacer(minLength: 18)
            }
            .padding(.top, 5)
            .padding(.bottom, 8)

            if editorStore.sidebarMode == .files {
                filesExplorerContent
            } else {
                chatsListContent
            }
        }
        .background { Theme.sidebar.ignoresSafeArea() }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            sidebarAccountFooter
        }
        .sheet(isPresented: $isAccountSheetPresented) {
            AccountSignInView()
        }
        .sheet(item: Binding(
            get: { editorStore.pendingFileAction },
            set: { editorStore.pendingFileAction = $0 }
        )) { action in
            FileActionPromptSheet(store: editorStore, action: action)
        }
        .onChange(of: runtime.isGenerating) { wasGenerating, nowGenerating in
            if nowGenerating {
                lastGeneratingThreadID = runtime.activeThreadID
            } else if wasGenerating, let finishedID = lastGeneratingThreadID {
                if selectedThread?.id != finishedID || editorStore.sidebarMode != .chats {
                    unreadCompletedThreadIDs.insert(finishedID)
                }
                lastGeneratingThreadID = nil
            }
        }
        .onChange(of: selectedThread?.id) { _, newID in
            if let newID {
                unreadCompletedThreadIDs.remove(newID)
            }
        }
        .frame(minWidth: 236)
        .navigationSplitViewColumnWidth(min: 236, ideal: 268, max: 360)
    }

    // MARK: - VS Code-Style Mode Switcher (Default: Files)

    private var sidebarModeSwitcher: some View {
        HStack(spacing: 4) {
            ForEach(WorkspaceSidebarMode.allCases) { mode in
                let isSelected = editorStore.sidebarMode == mode
                Button {
                    withAnimation(.snappy(duration: 0.18)) {
                        editorStore.sidebarMode = mode
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: mode.symbolName)
                            .font(.system(size: 11.5, weight: .medium))
                        Text(mode.title)
                            .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        if mode == .chats && (runtime.isGenerating || !unreadCompletedThreadIDs.isEmpty) {
                            Circle()
                                .fill(
                                    runtime.pendingApproval != nil
                                        ? Color.orange
                                        : (runtime.isGenerating ? Color.green : Color.accentColor)
                                )
                                .frame(width: 6, height: 6)
                                .symbolEffect(.pulse, isActive: runtime.isGenerating)
                        }
                    }
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5.5)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(
                                isSelected
                                    ? Color.primary.opacity(colorScheme == .dark ? 0.11 : 0.08)
                                    : Color.clear
                            )
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.045 : 0.035))
        )
    }

    // MARK: - Native File Explorer Pane

    private var filesExplorerContent: some View {
        VStack(spacing: 0) {
            if let rootURL = editorStore.rootURL {
                HStack(spacing: 6) {
                    Button {
                        editorStore.presentOpenFolderPanel { newURL in
                            syncActiveThreadWorkspace(newURL)
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: editorStore.isMultiRoot ? "folder.fill.badge.plus" : "folder.fill")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Theme.folder)
                            Text(
                                editorStore.isMultiRoot
                                    ? "WORKSPACE (\(editorStore.allWorkspaceFolders.count))"
                                    : rootURL.lastPathComponent.uppercased()
                            )
                            .font(.system(size: 10.5, weight: .semibold))
                            .tracking(0.4)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Change Primary Workspace Folder (⌘O)")

                    Spacer(minLength: 4)

                    HStack(spacing: 2) {
                        explorerIconButton("plus.rectangle.on.folder", help: "Add Folder to Workspace") {
                            editorStore.presentAddFolderPanel()
                        }
                        explorerIconButton("doc.badge.plus", help: "New File") {
                            editorStore.promptNewFile(in: rootURL)
                        }
                        explorerIconButton("folder.badge.plus", help: "New Folder") {
                            editorStore.promptNewFolder(in: rootURL)
                        }
                        explorerIconButton(
                            editorStore.showHiddenFiles ? "eye.fill" : "eye.slash",
                            help: editorStore.showHiddenFiles ? "Hide Hidden Files" : "Show Hidden Files"
                        ) {
                            editorStore.toggleHiddenFiles()
                        }
                        explorerIconButton("arrow.clockwise", help: "Refresh Explorer") {
                            editorStore.refreshWorkspace()
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)

                FileExplorerOutlineView(
                    store: editorStore,
                    revision: editorStore.fileTreeRevision,
                    activeFilePath: editorStore.activeTab?.url.path
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("No Folder Open")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.9))
                    Text("Open a project folder to browse and edit files natively.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                    Button("Open Folder…") {
                        editorStore.presentOpenFolderPanel { newURL in
                            syncActiveThreadWorkspace(newURL)
                        }
                    }
                    .buttonStyle(.glass)
                    .padding(.top, 2)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func explorerIconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func syncActiveThreadWorkspace(_ url: URL) {
        if let thread = selectedThread ?? threads.first {
            thread.setWorkspace(url: url)
            try? modelContext.save()
        }
    }

    // MARK: - Conversations List Pane

    private var chatsListContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)

                TextField("Search chats", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))

                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear Search")
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.05))
            )
            .padding(.horizontal, 12)
            .padding(.top, 2)
            .padding(.bottom, 6)

            Button(action: onNewThread) {
                HStack(spacing: 7) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("New Chat")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.92))
                    Spacer()
                    Text("⌘N")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6.5)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.055 : 0.045))
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
            .help("New Conversation (⌘N)")

            List(selection: $selectedThread) {
                if !pinnedThreads.isEmpty {
                    Section {
                        ForEach(pinnedThreads) { thread in
                            sidebarRow(for: thread)
                        }
                    } header: {
                        Text("Pinned").foregroundStyle(Theme.inkSoft)
                    }
                }

                Section {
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
                } header: {
                    Text(pinnedThreads.isEmpty ? "Conversations" : "Recent").foregroundStyle(Theme.inkSoft)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .scrollEdgeEffectStyle(.soft, for: .vertical)
        }
    }

    private func sidebarRow(for thread: AgentThread) -> some View {
        let isRunning = runtime.isGenerating(in: thread.id)
        let needsApproval = isRunning && runtime.pendingApproval != nil
        let hasUnread = unreadCompletedThreadIDs.contains(thread.id)
        return ThreadSidebarRow(
            thread: thread,
            isRenaming: renamingThreadID == thread.id,
            renameDraft: $renameDraft,
            isRunning: isRunning,
            needsApproval: needsApproval,
            liveStatusText: isRunning ? runtime.activeStatusText : "",
            hasUnreadCompletion: hasUnread,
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

// MARK: - Inline File Action Prompt Sheet (New File / New Folder / Rename)

private struct FileActionPromptSheet: View {
    @Bindable var store: WorkspaceEditorStore
    let action: WorkspaceEditorStore.PendingFileAction
    @FocusState private var isFocused: Bool

    private var title: String {
        switch action.kind {
        case .newFile: return "New File"
        case .newFolder: return "New Folder"
        case .rename: return "Rename"
        }
    }

    private var placeholder: String {
        switch action.kind {
        case .newFile: return "e.g. ViewModel.swift"
        case .newFolder: return "e.g. Components"
        case .rename: return "New name"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))

            TextField(placeholder, text: Binding(
                get: { store.pendingFileAction?.draftName ?? "" },
                set: { store.pendingFileAction?.draftName = $0 }
            ))
            .textFieldStyle(.roundedBorder)
            .focused($isFocused)
            .onSubmit {
                store.commitPendingFileAction()
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    store.pendingFileAction = nil
                }
                .keyboardShortcut(.cancelAction)

                Button("Confirm") {
                    store.commitPendingFileAction()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(18)
        .frame(width: 340)
        .onAppear {
            isFocused = true
        }
    }
}

private struct ThreadSidebarRow: View {
    let thread: AgentThread
    let isRenaming: Bool
    @Binding var renameDraft: String
    let isRunning: Bool
    let needsApproval: Bool
    let liveStatusText: String
    let hasUnreadCompletion: Bool
    let onBeginRename: () -> Void
    let onCommitRename: () -> Void
    let onCancelRename: () -> Void

    @FocusState private var isRenameFieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2.5) {
            HStack(spacing: 6) {
                if isRunning {
                    if needsApproval {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 7, height: 7)
                    } else {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.68)
                            .frame(width: 11, height: 11)
                    }
                }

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
                        .font(.system(size: 13.5, weight: isRunning || hasUnreadCompletion ? .medium : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .onTapGesture(count: 2) {
                            onBeginRename()
                        }
                }

                Spacer(minLength: 4)

                if hasUnreadCompletion && !isRunning {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 6.5, height: 6.5)
                }

                if thread.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.tertiary)
                }
            }

            if needsApproval {
                Text("Needs approval")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.orange)
                    .lineLimit(1)
            } else if isRunning {
                Text(liveStatusText.isEmpty ? "Working…" : liveStatusText)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.accentColor.opacity(0.92))
                    .lineLimit(1)
            } else {
                Text(thread.updatedAt, format: .relative(presentation: .named))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 3)
    }
}
