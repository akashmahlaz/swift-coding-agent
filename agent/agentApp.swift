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
    func applicationWillTerminate(_ notification: Notification) {
        ManagedBackgroundProcessManager.shared.stopAll()
        NativeTerminalSession.stopAllActiveSessions()
        SerializedLSPActor.terminateAllTrackedProcesses()
        NativeMCPConnection.terminateAllTrackedProcesses()
    }
}

@main
struct agentApp: App {
    @NSApplicationDelegateAdaptor(AgentAppDelegate.self) private var appDelegate
    @State private var runtime = AgentRuntime()
    @State private var authService = ChatGPTAuthService.shared

    /// Permanent, app-owned SQLite store at `~/Library/Application Support/akash.agent/AgentStore.sqlite`.
    /// Automatically migrates any legacy sandboxed (`~/Library/Containers/akash.agent/...`) or
    /// default SwiftData store + credentials vault once on first launch so quitting, rebooting,
    /// or rebuilding in Xcode NEVER loses conversations, providers, or API keys.
    var sharedModelContainer: ModelContainer = {
        let schema = Schema([
            AgentThread.self,
            AgentMessage.self,
            ToolExecutionEvent.self,
            CustomProvider.self,
            LocalCoreAIModel.self,
        ])

        let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "akash.agent", category: "SwiftData")
        let storeURL = Self.resolvePersistentStoreURL(logger: logger)
        let modelConfiguration = ModelConfiguration(
            "AgentStore",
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
        let appDir = appSupport.appendingPathComponent("akash.agent", isDirectory: true)
        if !fm.fileExists(atPath: appDir.path) {
            try? fm.createDirectory(at: appDir, withIntermediateDirectories: true)
        }

        let targetStore = appDir.appendingPathComponent("AgentStore.sqlite")

        // One-time migration from legacy sandbox container or default.store (preserves all threads & providers)
        if !fm.fileExists(atPath: targetStore.path) {
            let legacyContainerAppSupport = URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Library/Containers/akash.agent/Data/Library/Application Support", isDirectory: true)

            let candidateStores: [URL] = [
                legacyContainerAppSupport.appendingPathComponent("default.store"),
                appSupport.appendingPathComponent("default.store"),
            ]

            for legacy in candidateStores where fm.fileExists(atPath: legacy.path) {
                var copiedMain = false
                for suffix in ["", "-shm", "-wal"] {
                    let src = URL(fileURLWithPath: legacy.path + suffix)
                    let dst = URL(fileURLWithPath: targetStore.path + suffix)
                    guard fm.fileExists(atPath: src.path), !fm.fileExists(atPath: dst.path) else { continue }
                    if (try? fm.copyItem(at: src, to: dst)) != nil, suffix.isEmpty {
                        copiedMain = true
                    }
                }
                if copiedMain {
                    logger.info("Migrated legacy SwiftData store from \(legacy.path, privacy: .public) to \(targetStore.path, privacy: .public)")
                    break
                }
            }

            // Also migrate legacy sandboxed credentials vault so saved provider API keys carry over
            let legacyVaultDir = legacyContainerAppSupport.appendingPathComponent("akash.agent", isDirectory: true)
            for filename in ["credentials.vault", ".vaultkey"] {
                let src = legacyVaultDir.appendingPathComponent(filename)
                let dst = appDir.appendingPathComponent(filename)
                if fm.fileExists(atPath: src.path), !fm.fileExists(atPath: dst.path) {
                    try? fm.copyItem(at: src, to: dst)
                }
            }
        }

        return targetStore
    }

    var body: some Scene {
        Window("Agent", id: "main-agent-window") {
            ContentView()
                .environment(runtime)
                .environment(authService)
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                .onAppear {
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
        .defaultSize(width: 1120, height: 760)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Conversation") {
                    runtime.requestNewConversation()
                }
                .keyboardShortcut("n", modifiers: .command)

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

        MenuBarExtra("Agent", systemImage: "apple.logo") {
            MenuBarQuickAgentView()
                .environment(runtime)
                .environment(authService)
                .modelContainer(sharedModelContainer)
        }
        .menuBarExtraStyle(.window)
    }
}
