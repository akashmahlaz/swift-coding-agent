//
//  agentApp.swift
//  agent
//

import AppIntents
import AppKit
import Foundation
import os
import SwiftData
import SwiftUI

final class AgentAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        MemoryPressureRelief.start()
    }

    weak var editorStore: WorkspaceEditorStore?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        editorStore?.confirmUnsavedChanges() == false ? .terminateCancel : .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        ManagedBackgroundProcessManager.shared.stopAll()
        NativeTerminalSession.stopAllActiveSessions()
        SerializedLSPActor.terminateAllTrackedProcesses()
        NativeMCPConnection.terminateAllTrackedProcesses()
        EditCheckpointStore.removeSpilledSnapshots()
    }
}

@main
struct agentApp: App {
    @NSApplicationDelegateAdaptor(AgentAppDelegate.self) private var appDelegate
    @State private var runtime = AgentRuntime()
    @State private var authService = ChatGPTAuthService.shared
    @State private var editorStore = WorkspaceEditorStore()

    /// Permanent, app-owned SQLite store at `~/Library/Application Support/akash.silicon/SiliconStore.sqlite`.
    /// Isolated from `akash.agent` so Silicon maintains its own threads, providers, and credentials.
    var sharedModelContainer: ModelContainer = {
        let schema = Schema([
            AgentThread.self,
            AgentMessage.self,
            ToolExecutionEvent.self,
            CustomProvider.self,
            LocalCoreAIModel.self,
        ])

        let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "akash.silicon", category: "SwiftData")
        let storeURL = Self.resolvePersistentStoreURL(logger: logger)
        let modelConfiguration = ModelConfiguration(
            "SiliconStore",
            schema: schema,
            url: storeURL,
            allowsSave: true,
            cloudKitDatabase: .none
        )

        do {
            return try ModelContainer(for: schema, configurations: [modelConfiguration])
        } catch {
            logger.error("Primary ModelContainer open failed at \(storeURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            let fm = FileManager.default
            let stamp = Int(Date().timeIntervalSince1970)
            for suffix in ["", "-shm", "-wal"] {
                let source = URL(fileURLWithPath: storeURL.path + suffix)
                guard fm.fileExists(atPath: source.path) else { continue }
                let backup = URL(fileURLWithPath: storeURL.path + ".backup-\(stamp)" + suffix)
                try? fm.moveItem(at: source, to: backup)
            }
            if let recreated = try? ModelContainer(for: schema, configurations: [modelConfiguration]) {
                return recreated
            }
            let fallback = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
            do {
                return try ModelContainer(for: schema, configurations: [fallback])
            } catch {
                fatalError("Could not create ModelContainer: \(error)")
            }
        }
    }()

    private static func resolvePersistentStoreURL(logger: Logger) -> URL {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        let appDir = appSupport.appendingPathComponent("akash.silicon", isDirectory: true)
        if !fm.fileExists(atPath: appDir.path) {
            try? fm.createDirectory(at: appDir, withIntermediateDirectories: true)
        }

        let targetStore = appDir.appendingPathComponent("SiliconStore.sqlite")
        logger.debug("Using Silicon SwiftData store at \(targetStore.path, privacy: .public)")
        return targetStore
    }

    var body: some Scene {
        Window("Silicon", id: "main-silicon-window") {
            ContentView()
                .environment(runtime)
                .environment(authService)
                .environment(editorStore)
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                .onAppear {
                    appDelegate.editorStore = editorStore
                    AgentAppBridge.shared.configure(
                        modelContainer: sharedModelContainer,
                        runtime: runtime
                    )
                    SpotlightIndexService.shared.configure(modelContainer: sharedModelContainer)
                    AgentAppShortcuts.updateAppShortcutParameters()
                    Task {
                        await authService.syncProviderIfConnected(in: sharedModelContainer)
                        await NativeMCPRegistry.shared.loadAndConnectEnabledServers()
                    }
                }
        }
        .modelContainer(sharedModelContainer)
        // PERMANENT UI RULE: Keep hiddenTitleBar with zero window toolbar header on sidebar & chat.
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 820)
        .commands {
            CommandGroup(replacing: .textEditing) {
                ForEach(EditorCommand.find) { command in
                    Button(command.title) { command.perform() }.keyboardShortcut(command.shortcut)
                }
                Divider()
                ForEach(EditorCommand.lines) { command in
                    Button(command.title) { command.perform() }.keyboardShortcut(command.shortcut)
                }
            }

            CommandGroup(replacing: .newItem) {
                Button("Open Folder…") {
                    editorStore.presentOpenFolderPanel()
                }
                .keyboardShortcut("o", modifiers: .command)

                Button("Quick Open…") {
                    editorStore.isQuickOpenPresented.toggle()
                }
                .keyboardShortcut("p", modifiers: .command)

                Button("New Conversation") {
                    runtime.requestNewConversation()
                }
                .keyboardShortcut("n", modifiers: .command)

                Divider()

                Button("Save") {
                    editorStore.saveActiveTab()
                }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(editorStore.activeTab == nil)

                Button("Close Tab") {
                    editorStore.closeActiveTab()
                }
                .keyboardShortcut("w", modifiers: .command)
                .disabled(editorStore.activeTab == nil)

                Button("Next Tab") { editorStore.selectAdjacentTab(offset: 1) }
                    .keyboardShortcut("]", modifiers: [.command, .shift])
                    .disabled(editorStore.openTabs.count < 2)

                Button("Previous Tab") { editorStore.selectAdjacentTab(offset: -1) }
                    .keyboardShortcut("[", modifiers: [.command, .shift])
                    .disabled(editorStore.openTabs.count < 2)

                Divider()

                ForEach(Array(WorkspaceSidebarMode.allCases.prefix(9).enumerated()), id: \.element) { index, mode in
                    Button("Show \(mode.title)") { editorStore.showSidebar(mode) }
                        .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                }

                Button("Find in Files…") { editorStore.showSidebar(.search) }
                    .keyboardShortcut("f", modifiers: [.command, .shift])

                Divider()

                Button("Toggle Agent Panel") {
                    withAnimation(.snappy(duration: 0.22)) {
                        editorStore.isAgentPanelOpen.toggle()
                    }
                }
                .keyboardShortcut("l", modifiers: .command)

                Button("Quick Ask (⌥Space)") {
                    QuickAskPanelController.shared.toggle()
                }

                Button("Toggle Terminal") {
                    runtime.requestToggleTerminal()
                }
                .keyboardShortcut("j", modifiers: .command)

                Divider()

                Button("Export Conversation as Markdown…") {
                    runtime.requestExportActiveConversation()
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
            }
        }

        Settings {
            SettingsView()
                .environment(runtime)
                .environment(authService)
                .modelContainer(sharedModelContainer)
        }

        MenuBarExtra("Silicon", systemImage: "apple.logo") {
            MenuBarQuickAgentView()
                .environment(runtime)
                .environment(authService)
                .modelContainer(sharedModelContainer)
        }
        .menuBarExtraStyle(.window)
    }
}
