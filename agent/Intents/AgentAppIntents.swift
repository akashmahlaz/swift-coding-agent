//
//  AgentAppIntents.swift
//  agent
//

import AppIntents
import Foundation
import FoundationModels

struct AskAgentIntent: AppIntent {
    static let title: LocalizedStringResource = "Ask Agent"
    static let description = IntentDescription(
        "Send a direct prompt to Apple's on-device Foundation Model via Siri AI or Spotlight."
    )
    static let openAppWhenRun: Bool = false

    @Parameter(title: "Prompt")
    var prompt: String

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard case .available = SystemLanguageModel.default.availability else {
            let msg = "Apple Intelligence is not currently ready on this Mac."
            return .result(value: msg, dialog: IntentDialog(stringLiteral: msg))
        }

        let session = LanguageModelSession(model: .default)
        let response = try await session.respond(to: prompt)
        return .result(
            value: response.content,
            dialog: IntentDialog(stringLiteral: response.content)
        )
    }
}

struct AgentShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: AskAgentIntent(),
            phrases: [
                "Ask \(.applicationName)",
                "Run a task in \(.applicationName)"
            ],
            shortTitle: "Ask Agent",
            systemImageName: "sparkles"
        )
    }
}
