//
//  agentApp.swift
//  agent
//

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
        ])
        let modelConfiguration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)

        do {
            return try ModelContainer(for: schema, configurations: [modelConfiguration])
        } catch {
            fatalError("Could not create ModelContainer: \(error)")
        }
    }()

    var body: some Scene {
        WindowGroup(id: "main-agent-window") {
            ContentView()
                .environment(runtime)
        }
        .modelContainer(sharedModelContainer)
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1120, height: 760)

        MenuBarExtra("Agent", systemImage: "apple.logo") {
            MenuBarQuickAgentView()
                .environment(runtime)
                .modelContainer(sharedModelContainer)
        }
        .menuBarExtraStyle(.window)
    }
}
