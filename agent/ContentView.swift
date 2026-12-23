//
//  ContentView.swift
//  agent
//

import AppKit
import CoreSpotlight
import Foundation
import SwiftData
import SwiftUI

struct ContentView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.modelContext) private var modelContext
    @Environment(\.openWindow) private var openWindow
    @Environment(AgentRuntime.self) private var runtime
    @Environment(WorkspaceEditorStore.self) private var editorStore
    @Query(sort: \AgentThread.updatedAt, order: .reverse) private var threads: [AgentThread]

    @AppStorage("appAppearanceMode") private var appearanceRaw: String = AppAppearanceMode.system.rawValue
    @AppStorage("defaultNewThreadModelID") private var defaultModelID: String = "apple.on_device"
    @AppStorage("appTypographyStyle") private var typographyRaw: String = AppTypographyStyle.studio.rawValue

    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var selectedThread: AgentThread?
    @State private var searchText: String = ""
    @State private var draftText: String = ""
    @State private var draftAttachments: [DraftAttachment] = []
    @State private var sidebarToggleCount: Int = 0
    @State private var newChatBounceCount: Int = 0
    @State private var handledNewThreadRequestCount: Int = 0
    @State private var dockHeight: CGFloat = 112
    @State private var detailCanvasHeight: CGFloat = 700
    @State private var terminalStore = TerminalPanelStore()
    @State private var isTerminalOpen: Bool = false
    @State private var terminalHeight: CGFloat = 280
    @State private var agentPanelWidth: CGFloat = 430

    // Native SwiftUI async Markdown export state (zero NSSavePanel.runModal)
    @State private var isExportingMarkdown: Bool = false
    @State private var exportDocument = MarkdownExportDocument()
    @State private var exportFilename: String = "Conversation.md"

    private var preferredScheme: ColorScheme? {
        switch AppAppearanceMode(rawValue: appearanceRaw) ?? .system {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    private var typographyStyle: AppTypographyStyle {
        AppTypographyStyle(rawValue: typographyRaw) ?? .studio
    }

    private var heroFont: Font {
        switch typographyStyle {
        case .studio:
            return .system(size: 31, weight: .medium, design: .default)
        case .editorial:
            return .system(size: 34, weight: .regular, design: .serif)
        case .rounded:
            return .system(size: 31, weight: .medium, design: .rounded)
        }
    }

    private var heroTracking: CGFloat {
        switch typographyStyle {
        case .studio: return -0.65
        case .editorial: return -0.35
        case .rounded: return -0.45
        }
    }

    private var userFirstName: String {
        let full = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = full.split(separator: " ").first, !first.isEmpty else {
            return ""
        }
        return String(first)
    }

    private var heroGreeting: String {
        if userFirstName.isEmpty {
            return "What’s on your mind?"
        }
        return "Hi \(userFirstName), what’s on your mind?"
    }

    private func modelBinding(for thread: AgentThread) -> Binding<String> {
        Binding(
            get: { thread.selectedModelID },
            set: { newModelID in
                thread.selectedModelID = newModelID
                defaultModelID = newModelID
                thread.profile = (newModelID == "apple.private_cloud") ? .privateCloud : .onDevice
                try? modelContext.save()
                runtime.updateActiveModel(
                    for: thread.id,
                    selectedModelID: newModelID,
                    modelContext: modelContext
                )
                runtime.prewarmSession(for: thread, modelContext: modelContext)
            }
        )
    }

    private func workspaceBinding(for thread: AgentThread) -> Binding<URL?> {
        Binding(
            get: { thread.resolvedWorkspaceURL ?? editorStore.rootURL },
            set: { newURL in
                thread.setWorkspace(url: newURL)
                WorkspaceContextBridge.shared.setActiveWorkspacePath(newURL?.path)
                if let newURL {
                    editorStore.openWorkspace(url: newURL)
                }
                try? modelContext.save()
            }
        )
    }

    private func sendDraft(in thread: AgentThread) {
        if let root = editorStore.rootURL {
            if thread.resolvedWorkspaceURL?.path != root.path {
                thread.setWorkspace(url: root)
                try? modelContext.save()
            }
            WorkspaceContextBridge.shared.setActiveWorkspacePath(root.path)
        }
        let text = draftText
        let attached = draftAttachments
        draftText = ""
        draftAttachments = []
        runtime.send(
            prompt: text,
            attachments: attached,
            in: thread,
            modelContext: modelContext
        )
    }

    var body: some View {
        // PERMANENT UI RULE (NEVER VIOLATE):
        // 1. NEVER add a titlebar/toolbar header bar to the sidebar or agent chat canvas.
        // 2. NEVER add `.toolbar { ToolbarItem(...) }` or remove `.toolbar(removing: .sidebarToggle)`.
        // 3. Keep the sidebar open/close toggle OUTSIDE the sidebar (top-left of the detail canvas).
        NavigationSplitView(columnVisibility: $columnVisibility) {
            ThreadSidebarView(
                threads: threads,
                selectedThread: $selectedThread,
                searchText: $searchText,
                onNewThread: createNewThread,
                onDeleteThread: deleteThread,
                onExportThread: beginMarkdownExport
            )
            .navigationSplitViewColumnWidth(min: 264, ideal: 304, max: 420)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            ZStack {
                Theme.canvas
                    .ignoresSafeArea()

                if editorStore.hasOpenEditorTabs {
                    editorSplitContent
                } else if let thread = activeThread {
                    agentCanvas(for: thread, includeTerminalDrawer: true, isSidePanel: false)
                }

                quickOpenOverlay
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { newHeight in
                if newHeight > 100, abs(detailCanvasHeight - newHeight) > 0.5 {
                    Task { @MainActor in
                        detailCanvasHeight = newHeight
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                floatingTopLeftControls
            }
            .navigationTitle("")
            .toolbar(removing: .title)
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        }
        .preferredColorScheme(preferredScheme)
        .fileExporter(
            isPresented: $isExportingMarkdown,
            document: exportDocument,
            contentType: MarkdownExportDocument.markdownType,
            defaultFilename: exportFilename
        ) { _ in }
        .onAppear {
            ensureInitialThread()
            consumePendingNavigationRequests()
            if let thread = activeThread {
                if let root = editorStore.rootURL {
                    thread.setWorkspace(url: root)
                    WorkspaceContextBridge.shared.setActiveWorkspacePath(root.path)
                } else if let existingWorkspace = thread.resolvedWorkspaceURL {
                    editorStore.openWorkspace(url: existingWorkspace, persist: false)
                }
                runtime.prewarmSession(for: thread, modelContext: modelContext)
            }
            // Prewarm the integrated /bin/zsh PTY in the background so the first ⌘J is instant
            let initialCwd = editorStore.rootURL?.path ?? activeThread?.resolvedWorkspaceURL?.path
            Task { @MainActor in
                terminalStore.ensureStarted(in: initialCwd)
            }
            QuickAskPanelController.shared.configure(
                modelContainer: modelContext.container,
                runtime: runtime,
                onOpenMainWindow: { openWindow(id: "main-silicon-window") }
            )
            GlobalHotKeyService.shared.configure {
                QuickAskPanelController.shared.toggle()
            }
        }
        .onChange(of: editorStore.sidebarRevealCount) {
            if columnVisibility == .detailOnly {
                withAnimation(.snappy(duration: 0.22)) { columnVisibility = .all }
            }
        }
        .onChange(of: editorStore.rootURL?.path) { _, newPath in
            if let newURL = editorStore.rootURL {
                if let thread = activeThread {
                    thread.setWorkspace(url: newURL)
                    try? modelContext.save()
                }
                withAnimation(.snappy(duration: 0.22)) {
                    columnVisibility = .all
                    editorStore.sidebarMode = .files
                }
            }
            WorkspaceContextBridge.shared.setActiveWorkspacePath(newPath)
        }
        .onChange(of: selectedThread?.id) { _, _ in
            if let thread = activeThread {
                if let root = editorStore.rootURL, thread.resolvedWorkspaceURL == nil {
                    thread.setWorkspace(url: root)
                }
                runtime.prewarmSession(for: thread, modelContext: modelContext)
            }
        }
        .onChange(of: threads.count) { _, newCount in
            if newCount == 0 {
                createNewThread()
            } else if selectedThread == nil {
                selectedThread = threads.first
            }
        }
        .onChange(of: defaultModelID) { _, newDefault in
            if let thread = activeThread, thread.messages.isEmpty, thread.selectedModelID != newDefault {
                thread.selectedModelID = newDefault
                thread.profile = (newDefault == "apple.private_cloud") ? .privateCloud : .onDevice
                try? modelContext.save()
                runtime.updateActiveModel(for: thread.id, selectedModelID: newDefault, modelContext: modelContext)
                runtime.prewarmSession(for: thread, modelContext: modelContext)
            }
        }
        .onChange(of: runtime.pendingOpenThreadID) { _, newID in
            if let newID {
                openThread(withID: newID)
                runtime.pendingOpenThreadID = nil
            }
        }
        .onChange(of: runtime.pendingSearchQuery) { _, newQuery in
            if let newQuery {
                applySidebarSearch(newQuery)
                runtime.pendingSearchQuery = nil
            }
        }
        .onChange(of: runtime.pendingNewThreadRequestCount) { _, newCount in
            if newCount > handledNewThreadRequestCount {
                handlePendingNewConversation()
            }
        }
        .onChange(of: runtime.pendingExportRequestCount) { _, _ in
            if let thread = activeThread, !thread.messages.isEmpty {
                beginMarkdownExport(for: thread)
            }
        }
        .onChange(of: runtime.pendingToggleTerminalCount) { _, _ in
            withTransaction(Transaction(animation: nil)) {
                isTerminalOpen.toggle()
            }
        }
        .onChange(of: runtime.pendingTerminalCommandCount) { _, _ in
            guard let cmd = runtime.pendingTerminalCommand, !cmd.isEmpty else { return }
            runtime.pendingTerminalCommand = nil
            let cwd = editorStore.rootURL?.path ?? activeThread?.resolvedWorkspaceURL?.path
            withTransaction(Transaction(animation: nil)) {
                isTerminalOpen = true
            }
            terminalStore.ensureStarted(in: cwd)
            terminalStore.activeSession.write(cmd + "\r")
        }
        .onContinueUserActivity(CSSearchableItemActionType) { userActivity in
            handleSpotlightItemContinuation(userActivity)
        }
        .onContinueUserActivity(CSQueryContinuationActionType) { userActivity in
            handleSpotlightQueryContinuation(userActivity)
        }
    }

    // MARK: - Extracted Editor Split, Quick Open & Floating Controls

    @ViewBuilder
    private var editorSplitContent: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                WorkspaceEditorPaneView(
                    store: editorStore,
                    leadingTabInset: columnVisibility == .detailOnly ? 116 : 50
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if let thread = activeThread {
                    GlassTerminalDrawerView(
                        store: terminalStore,
                        workspaceURL: editorStore.rootURL ?? thread.resolvedWorkspaceURL,
                        isVisible: isTerminalOpen,
                        drawerHeight: $terminalHeight,
                        availableHeight: max(220, detailCanvasHeight - 80),
                        onSendToAgent: { output in
                            withTransaction(Transaction(animation: nil)) {
                                terminalStore.isMaximized = false
                            }
                            editorStore.isAgentPanelOpen = true
                            draftText = "Diagnose and fix this terminal output:\n```\n\(output)\n```"
                        },
                        onClose: {
                            withTransaction(Transaction(animation: nil)) {
                                isTerminalOpen = false
                            }
                        }
                    )
                    .frame(height: isTerminalOpen ? nil : 0, alignment: .top)
                    .clipped()
                    .opacity(isTerminalOpen ? 1 : 0)
                    .allowsHitTesting(isTerminalOpen)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if editorStore.isAgentPanelOpen, let thread = activeThread {
                Rectangle()
                    .fill(Theme.hairline)
                    .frame(width: 1)
                    .overlay {
                        Color.clear
                            .frame(width: 9)
                            .contentShape(Rectangle())
                            .onHover { hovering in
                                if hovering {
                                    NSCursor.resizeLeftRight.push()
                                } else {
                                    NSCursor.pop()
                                }
                            }
                            .gesture(
                                DragGesture(minimumDistance: 1)
                                    .onChanged { value in
                                        let proposed = agentPanelWidth - value.translation.width
                                        agentPanelWidth = min(max(proposed, 340), 680)
                                    }
                            )
                    }

                agentCanvas(for: thread, includeTerminalDrawer: false, isSidePanel: true)
                    .frame(width: agentPanelWidth)
                    .frame(maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var quickOpenOverlay: some View {
        if editorStore.isQuickOpenPresented {
            Color.black.opacity(colorScheme == .dark ? 0.42 : 0.18)
                .ignoresSafeArea()
                .onTapGesture {
                    editorStore.isQuickOpenPresented = false
                }

            VStack {
                QuickOpenPaletteView(store: editorStore)
                    .padding(.top, 72)
                Spacer()
            }
            .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
        }
    }

    private var floatingTopLeftControls: some View {
        // PERMANENT UI RULE (NEVER VIOLATE):
        // Sidebar toggle + New Conversation live OUTSIDE the sidebar as floating native
        // Liquid Glass controls with ZERO titlebar header band on either sidebar or chat.
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    sidebarToggleCount += 1
                    withAnimation(.snappy(duration: 0.25)) {
                        columnVisibility = (columnVisibility == .detailOnly) ? .all : .detailOnly
                    }
                } label: {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 13.5, weight: .medium))
                        .symbolEffect(.bounce, value: sidebarToggleCount)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .help(columnVisibility == .detailOnly ? "Show Sidebar" : "Hide Sidebar")
                .accessibilityLabel(columnVisibility == .detailOnly ? "Show Sidebar" : "Hide Sidebar")

                if !editorStore.hasOpenEditorTabs {
                    Button(action: createNewThread) {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 13.5, weight: .medium))
                            .symbolEffect(.bounce, value: newChatBounceCount)
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .help("New Conversation (⌘N)")
                    .accessibilityLabel("New Conversation")
                }
            }
        }
        .padding(.top, 5)
        .padding(.leading, columnVisibility == .detailOnly ? 78 : 12)
        .animation(.snappy(duration: 0.25), value: columnVisibility)
    }

    // MARK: - Reusable Agent Canvas (Full-Width or Right Split Panel)

    @ViewBuilder
    private func agentCanvas(for thread: AgentThread, includeTerminalDrawer: Bool, isSidePanel: Bool) -> some View {
        let isEmpty = thread.messages.isEmpty
        let showTerminalHere = includeTerminalDrawer && isTerminalOpen
        let isTerminalFull = showTerminalHere && terminalStore.isMaximized

        ZStack {
            // Soft light from above on the empty canvas, matching the lit edges of the surfaces
            if isEmpty && !showTerminalHere && !isSidePanel && colorScheme == .dark {
                EllipticalGradient(
                    colors: [Color(red: 0.72, green: 0.80, blue: 1.0).opacity(0.11), .clear],
                    center: UnitPoint(x: 0.5, y: -0.08),
                    endRadiusFraction: 0.72
                )
                .ignoresSafeArea(edges: .top)
                .allowsHitTesting(false)
            }

            // Keep ConversationCanvasView mounted continuously so sending the first
            // message never cold-mounts a ScrollView or tears down a safeAreaBar.
            ConversationCanvasView(
                thread: thread,
                runtime: runtime,
                bottomInset: max(124, dockHeight + 22) + (showTerminalHere ? terminalHeight : 0),
                topInset: isSidePanel ? 60 : 24, // clears the new-chat button
                onForkThread: { forked in
                    selectedThread = forked
                }
            )
            .opacity((isEmpty || isTerminalFull) ? 0 : 1)
            .allowsHitTesting(!isEmpty && !isTerminalFull)

            // Soft bottom gradient scrim so scrolling prose melts cleanly behind the floating composer
            if !isEmpty && !isTerminalFull {
                VStack {
                    Spacer()
                    LinearGradient(
                        colors: [
                            Theme.canvas.opacity(0),
                            Theme.canvas.opacity(0.88),
                            Theme.canvas
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: max(120, dockHeight + 34))
                }
                .ignoresSafeArea(edges: .bottom)
                .allowsHitTesting(false)
            }

            // Single persistent FloatingCommandDock across empty and active states
            VStack(spacing: 0) {
                Spacer(minLength: 0)

                if isEmpty && !showTerminalHere {
                    Text(isSidePanel ? "Ask Agent about this workspace" : heroGreeting)
                        .font(isSidePanel ? .system(size: 19, weight: .medium) : heroFont)
                        .tracking(isSidePanel ? -0.3 : heroTracking)
                        .foregroundStyle(Theme.ink)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                        .padding(.bottom, isSidePanel ? 18 : 26)
                        .transition(.opacity)
                }

                if !isTerminalFull {
                    FloatingCommandDock(
                        threadID: thread.id,
                        draftText: $draftText,
                        attachments: $draftAttachments,
                        selectedModelID: modelBinding(for: thread),
                        workspaceURL: workspaceBinding(for: thread),
                        runtime: runtime,
                        isHeroCentered: isEmpty && !showTerminalHere && !isSidePanel,
                        onSend: { sendDraft(in: thread) },
                        onStop: { runtime.stopGenerating() },
                        onSendQueued: { runtime.sendQueuedMessageNow(id: $0, in: thread, modelContext: modelContext) }
                    )
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height
                    } action: { newHeight in
                        if newHeight > 0, abs(dockHeight - newHeight) > 0.5 {
                            Task { @MainActor in
                                dockHeight = newHeight
                            }
                        }
                    }
                }

                if isEmpty && !showTerminalHere && !isSidePanel {
                    starterPrompts
                    Spacer(minLength: 0)
                }

                if includeTerminalDrawer {
                    GlassTerminalDrawerView(
                        store: terminalStore,
                        workspaceURL: editorStore.rootURL ?? thread.resolvedWorkspaceURL,
                        isVisible: isTerminalOpen,
                        drawerHeight: $terminalHeight,
                        availableHeight: max(220, detailCanvasHeight - 52),
                        onSendToAgent: { output in
                            withTransaction(Transaction(animation: nil)) {
                                terminalStore.isMaximized = false
                            }
                            draftText = "Diagnose and fix this terminal output:\n```\n\(output)\n```"
                        },
                        onClose: {
                            withTransaction(Transaction(animation: nil)) {
                                isTerminalOpen = false
                            }
                        }
                    )
                    .frame(height: isTerminalOpen ? nil : 0, alignment: .top)
                    .clipped()
                    .opacity(isTerminalOpen ? 1 : 0)
                    .allowsHitTesting(isTerminalOpen)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay(alignment: .topTrailing) {
            if isSidePanel {
                Button(action: createNewThread) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 13.5, weight: .medium))
                        .symbolEffect(.bounce, value: newChatBounceCount)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .help("New Conversation (⌘N)")
                .accessibilityLabel("New Conversation")
                .padding(.top, 5)
                .padding(.trailing, 12)
            }
        }
    }

    /// One-click starting points on the empty canvas. They fill the composer so the prompt can be edited first.
    private var starterPrompts: some View {
        let prompts = [
            ("Explain this project", "map", "Explain how this project is structured and where the main logic lives."),
            ("Find a bug", "ladybug", "Look for a likely bug in this project. Show me the cause before you change anything."),
            ("Review my changes", "arrow.triangle.branch", "Review my uncommitted git changes and point out real problems.")
        ]
        return HStack(spacing: 8) {
            ForEach(prompts, id: \.0) { title, symbol, prompt in
                Button {
                    draftText = prompt
                } label: {
                    Label(title, systemImage: symbol)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Theme.inkSoft)
                        .padding(.horizontal, 12)
                        .frame(height: 30)
                        .litCard(cornerRadius: 10)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 16)
        .opacity(draftText.isEmpty && draftAttachments.isEmpty ? 1 : 0)
        .allowsHitTesting(draftText.isEmpty && draftAttachments.isEmpty)
    }

    private var activeThread: AgentThread? {
        selectedThread ?? threads.first
    }

    private func beginMarkdownExport(for thread: AgentThread) {
        let prepared = ConversationExportService.makeExportDocument(for: thread)
        exportDocument = prepared.document
        exportFilename = prepared.defaultFilename
        isExportingMarkdown = true
    }

    private func consumePendingNavigationRequests() {
        if let threadID = runtime.pendingOpenThreadID {
            openThread(withID: threadID)
            runtime.pendingOpenThreadID = nil
        }
        if let query = runtime.pendingSearchQuery {
            applySidebarSearch(query)
            runtime.pendingSearchQuery = nil
        }
        if runtime.pendingNewThreadRequestCount > handledNewThreadRequestCount {
            handlePendingNewConversation()
        }
    }

    private func openThread(withID threadID: UUID) {
        if let match = threads.first(where: { $0.id == threadID }) {
            selectedThread = match
        } else {
            var descriptor = FetchDescriptor<AgentThread>(
                predicate: #Predicate<AgentThread> { $0.id == threadID }
            )
            descriptor.fetchLimit = 1
            if let match = (try? modelContext.fetch(descriptor))?.first {
                selectedThread = match
            }
        }
        NSApp.activate()
    }

    private func applySidebarSearch(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        withAnimation(.snappy(duration: 0.22)) {
            columnVisibility = .all
            editorStore.sidebarMode = .chats
            searchText = trimmed
        }
        NSApp.activate()
    }

    private func handlePendingNewConversation() {
        handledNewThreadRequestCount = runtime.pendingNewThreadRequestCount
        let prompt = runtime.pendingNewThreadPrompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        runtime.pendingNewThreadPrompt = nil
        if let prompt, !prompt.isEmpty {
            createNewThread()
            if let thread = selectedThread {
                runtime.send(prompt: prompt, in: thread, modelContext: modelContext)
            }
        } else if let current = selectedThread, current.messages.isEmpty {
            newChatBounceCount += 1
        } else {
            createNewThread()
        }
        NSApp.activate()
    }

    private func handleSpotlightItemContinuation(_ userActivity: NSUserActivity) {
        guard let identifier = userActivity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
              let threadID = SpotlightIndexService.threadID(from: identifier) else {
            return
        }
        openThread(withID: threadID)
    }

    private func handleSpotlightQueryContinuation(_ userActivity: NSUserActivity) {
        guard let query = userActivity.userInfo?[CSSearchQueryString] as? String else { return }
        applySidebarSearch(query)
    }

    private func ensureInitialThread() {
        if let first = threads.first {
            if selectedThread == nil {
                selectedThread = first
            }
        } else {
            createNewThread()
        }
    }

    private func createNewThread() {
        newChatBounceCount += 1
        let newThread = AgentThread()
        newThread.selectedModelID = defaultModelID
        newThread.profile = (defaultModelID == "apple.private_cloud") ? .privateCloud : .onDevice
        if let root = editorStore.rootURL {
            newThread.setWorkspace(url: root)
        }
        modelContext.insert(newThread)
        selectedThread = newThread
        editorStore.isAgentPanelOpen = true
    }

    private func deleteThread(_ thread: AgentThread) {
        let deletedID = thread.id
        runtime.resetSession(for: deletedID)
        SpotlightIndexService.shared.remove(threadID: deletedID)
        let remaining = threads.filter { $0.id != deletedID }
        modelContext.delete(thread)
        if remaining.isEmpty {
            let fresh = AgentThread()
            fresh.selectedModelID = defaultModelID
            fresh.profile = (defaultModelID == "apple.private_cloud") ? .privateCloud : .onDevice
            modelContext.insert(fresh)
            selectedThread = fresh
        } else if selectedThread?.id == deletedID {
            selectedThread = remaining.first
        }
        try? modelContext.save()
    }
}

#Preview {
    ContentView()
        .environment(AgentRuntime())
        .environment(ChatGPTAuthService.shared)
        .environment(WorkspaceEditorStore())
        .modelContainer(for: [AgentThread.self, AgentMessage.self, ToolExecutionEvent.self, CustomProvider.self, LocalCoreAIModel.self], inMemory: true)
}
