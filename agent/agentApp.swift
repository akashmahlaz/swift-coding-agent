//
//  agentApp.swift
//  agent
//

import AppIntents
import Foundation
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

        do {
            return try ModelContainer(for: schema, configurations: [modelConfiguration])
        } catch {
            // Dev schema changed — remove stale local store and recreate cleanly
            let storeURL = modelConfiguration.url
            let fm = FileManager.default
            for suffix in ["", "-shm", "-wal"] {
                let target = URL(fileURLWithPath: storeURL.path + suffix)
                try? fm.removeItem(at: target)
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
