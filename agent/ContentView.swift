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
    @Environment(\.modelContext) private var modelContext
    @Environment(\.openWindow) private var openWindow
    @Environment(AgentRuntime.self) private var runtime
    @Query(sort: \AgentThread.updatedAt, order: .reverse) private var threads: [AgentThread]
    @Query(sort: \CustomProvider.createdAt, order: .forward) private var customProviders: [CustomProvider]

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

    private func activeProviderKind(for thread: AgentThread) -> ProviderKind {
        let id = thread.selectedModelID
        if id == "apple.private_cloud" { return .applePrivateCloud }
        if id.hasPrefix("coreai.") { return .coreAI }
        if id.hasPrefix("custom.") {
            let uuidPart = String(id.dropFirst(7)).components(separatedBy: "::").first ?? ""
            if let uuid = UUID(uuidString: uuidPart),
               let provider = customProviders.first(where: { $0.id == uuid }) {
                return provider.kind
            }
            return .custom
        }
        return .appleOnDevice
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

    private func sendDraft(in thread: AgentThread) {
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
            .toolbar(removing: .sidebarToggle)
        } detail: {
            ZStack(alignment: .topLeading) {
                if let thread = activeThread {
                    let isEmpty = thread.sortedMessages.isEmpty

                    // Living provider-aware obsidian/alabaster studio canvas + reactive aura
                    AmbientAuraView(
                        providerKind: activeProviderKind(for: thread),
                        isCompact: !isEmpty,
                        isActive: !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !draftAttachments.isEmpty || runtime.isGenerating
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()

                    if isEmpty {
                        VStack(spacing: 0) {
                            Spacer(minLength: 0)

                            Text(heroGreeting)
                                .font(heroFont)
                                .tracking(heroTracking)
                                .foregroundStyle(.primary.opacity(0.92))
                                .multilineTextAlignment(.center)
                                .padding(.bottom, 26)
                                .transition(.opacity.combined(with: .move(edge: .top)))

                            FloatingCommandDock(
                                draftText: $draftText,
                                attachments: $draftAttachments,
                                selectedModelID: modelBinding(for: thread),
                                runtime: runtime,
                                isHeroCentered: true,
                                onSend: { sendDraft(in: thread) },
                                onStop: { runtime.stopGenerating() }
                            )

                            Spacer(minLength: 0)
                        }
                        .transition(.opacity)
                    } else {
                        // Official macOS 27 safeAreaBar(edge: .bottom) natively insets the ScrollView
                        // and extends the soft scroll edge effect behind the floating composer dock.
                        ConversationCanvasView(
                            thread: thread,
                            runtime: runtime
                        )
                        .safeAreaBar(edge: .bottom, spacing: 0) {
                            FloatingCommandDock(
                                draftText: $draftText,
                                attachments: $draftAttachments,
                                selectedModelID: modelBinding(for: thread),
                                runtime: runtime,
                                isHeroCentered: false,
                                onSend: { sendDraft(in: thread) },
                                onStop: { runtime.stopGenerating() }
                            )
                        }
                        .transition(.opacity)
                    }
                } else {
                    Color.clear
                }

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
                .padding(.top, 12)
                .padding(.leading, columnVisibility == .detailOnly ? 78 : 14)
                .animation(.snappy(duration: 0.25), value: columnVisibility)
            }
            .animation(.spring(response: 0.45, dampingFraction: 0.88), value: activeThread?.sortedMessages.isEmpty ?? true)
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
                runtime.prewarmSession(for: thread, modelContext: modelContext)
            }
            QuickAskPanelController.shared.configure(
                modelContainer: modelContext.container,
                runtime: runtime,
                onOpenMainWindow: { openWindow(id: "main-agent-window") }
            )
            GlobalHotKeyService.shared.configure {
                QuickAskPanelController.shared.toggle()
            }
        }
        .onChange(of: selectedThread?.id) { _, _ in
            if let thread = activeThread {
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
        .onContinueUserActivity(CSSearchableItemActionType) { userActivity in
            handleSpotlightItemContinuation(userActivity)
        }
        .onContinueUserActivity(CSQueryContinuationActionType) { userActivity in
            handleSpotlightQueryContinuation(userActivity)
        }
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
            withAnimation(.snappy) {
                selectedThread = match
            }
        } else {
            var descriptor = FetchDescriptor<AgentThread>(
                predicate: #Predicate<AgentThread> { $0.id == threadID }
            )
            descriptor.fetchLimit = 1
            if let match = (try? modelContext.fetch(descriptor))?.first {
                withAnimation(.snappy) {
                    selectedThread = match
                }
            }
        }
        NSApp.activate()
    }

    private func applySidebarSearch(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        withAnimation(.snappy(duration: 0.22)) {
            columnVisibility = .all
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
        withAnimation(.snappy) {
            let newThread = AgentThread()
            newThread.selectedModelID = defaultModelID
            newThread.profile = (defaultModelID == "apple.private_cloud") ? .privateCloud : .onDevice
            modelContext.insert(newThread)
            selectedThread = newThread
        }
    }

    private func deleteThread(_ thread: AgentThread) {
        withAnimation(.snappy) {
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
}

#Preview {
    ContentView()
        .environment(AgentRuntime())
        .modelContainer(for: [AgentThread.self, AgentMessage.self, ToolExecutionEvent.self, CustomProvider.self, LocalCoreAIModel.self], inMemory: true)
}
