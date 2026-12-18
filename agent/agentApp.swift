//
//  agentApp.swift
//  agent
//

import AppIntents
import Foundation
import os
import SwiftData
import SwiftUI

@main
struct agentApp: App {
    @State private var runtime = AgentRuntime()

    var sharedModelContainer: ModelContainer = {
        let schema = Schema([
            AgentThread.self,
            AgentMessage.self,
            ToolExecutionEvent.self,
            CustomProvider.self,
            LocalCoreAIModel.self,
        ])
        let modelConfiguration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)

        let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "agent", category: "SwiftData")
        do {
            return try ModelContainer(for: schema, configurations: [modelConfiguration])
        } catch {
            logger.error("Primary ModelContainer open failed: \(error.localizedDescription, privacy: .public)")
            // Never silently delete user data: archive the incompatible store to a timestamped backup
            // before recreating a clean store.
            let storeURL = modelConfiguration.url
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

    var body: some Scene {
        Window("Agent", id: "main-agent-window") {
            ContentView()
                .environment(runtime)
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                .onAppear {
                    AgentAppBridge.shared.configure(
                        modelContainer: sharedModelContainer,
                        runtime: runtime
                    )
                    SpotlightIndexService.shared.configure(modelContainer: sharedModelContainer)
                    AgentAppShortcuts.updateAppShortcutParameters()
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
                .modelContainer(sharedModelContainer)
        }

        MenuBarExtra("Agent", systemImage: "apple.logo") {
            MenuBarQuickAgentView()
                .environment(runtime)
                .modelContainer(sharedModelContainer)
        }
        .menuBarExtraStyle(.window)
    }
}
