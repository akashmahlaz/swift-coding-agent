//
//  AgentAppIntents.swift
//  agent
//

import AppIntents
import AppKit
import CoreSpotlight
import Foundation
import FoundationModels
import SwiftData

// MARK: - App Intents Runtime Bridge

@MainActor
final class AgentAppBridge {
    static let shared = AgentAppBridge()

    weak var runtime: AgentRuntime?
    var modelContainer: ModelContainer?

    private init() {}

    func configure(modelContainer: ModelContainer, runtime: AgentRuntime) {
        self.modelContainer = modelContainer
        self.runtime = runtime
    }
}

// MARK: - Conversation App Entity (CoreSpotlight + Siri 2.0 + Shortcuts)

struct ConversationEntity: IndexedEntity, Sendable {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = TypeDisplayRepresentation(
        name: "Conversation",
        numericFormat: "\(placeholder: .int) conversations"
    )

    static let defaultQuery = ConversationEntityQuery()

    let id: UUID

    @Property(title: "Title")
    var title: String

    @Property(title: "Last Updated")
    var updatedAt: Date

    @Property(title: "Pinned")
    var isPinned: Bool

    @Property(title: "Message Count")
    var messageCount: Int

    var displayRepresentation: DisplayRepresentation {
        let subtitleText = updatedAt.formatted(.relative(presentation: .named))
        let symbolName = isPinned ? "pin.fill" : "bubble.left.and.text.bubble.right"
        return DisplayRepresentation(
            title: "\(title)",
            subtitle: "\(subtitleText)",
            image: .init(systemName: symbolName)
        )
    }

    init(id: UUID, title: String, updatedAt: Date, isPinned: Bool, messageCount: Int) {
        self.id = id
        self.title = title
        self.updatedAt = updatedAt
        self.isPinned = isPinned
        self.messageCount = messageCount
    }

    @MainActor
    init(thread: AgentThread) {
        let cleanTitle = thread.title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.id = thread.id
        self.title = cleanTitle.isEmpty ? "Conversation" : cleanTitle
        self.updatedAt = thread.updatedAt
        self.isPinned = thread.isPinned
        self.messageCount = thread.messages.count
    }
}

// MARK: - Conversation Entity Query

nonisolated struct ConversationEntityQuery: EntityStringQuery, Sendable {
    func entities(for identifiers: [UUID]) async throws -> [ConversationEntity] {
        await MainActor.run {
            guard let container = AgentAppBridge.shared.modelContainer, !identifiers.isEmpty else { return [] }
            let context = ModelContext(container)
            let descriptor = FetchDescriptor<AgentThread>(
                predicate: #Predicate<AgentThread> { identifiers.contains($0.id) },
                sortBy: [SortDescriptor(\AgentThread.updatedAt, order: .reverse)]
            )
            guard let threads = try? context.fetch(descriptor) else { return [] }
            return threads.map { ConversationEntity(thread: $0) }
        }
    }

    func entities(matching string: String) async throws -> [ConversationEntity] {
        await MainActor.run {
            guard let container = AgentAppBridge.shared.modelContainer else { return [] }
            let query = string.trimmingCharacters(in: .whitespacesAndNewlines)
            let context = ModelContext(container)
            var descriptor = FetchDescriptor<AgentThread>(
                sortBy: [SortDescriptor(\AgentThread.updatedAt, order: .reverse)]
            )
            if query.isEmpty {
                descriptor.fetchLimit = 20
            }
            guard let threads = try? context.fetch(descriptor) else { return [] }
            return threads
                .filter { thread in
                    guard !thread.messages.isEmpty else { return false }
                    if query.isEmpty { return true }
                    return thread.title.localizedCaseInsensitiveContains(query) ||
                        thread.messages.contains { $0.content.localizedCaseInsensitiveContains(query) }
                }
                .prefix(20)
                .map { ConversationEntity(thread: $0) }
        }
    }

    func suggestedEntities() async throws -> [ConversationEntity] {
        await MainActor.run {
            guard let container = AgentAppBridge.shared.modelContainer else { return [] }
            let context = ModelContext(container)
            var pinnedDescriptor = FetchDescriptor<AgentThread>(
                predicate: #Predicate<AgentThread> { $0.isPinned },
                sortBy: [SortDescriptor(\AgentThread.updatedAt, order: .reverse)]
            )
            pinnedDescriptor.fetchLimit = 15

            var recentDescriptor = FetchDescriptor<AgentThread>(
                predicate: #Predicate<AgentThread> { !$0.isPinned },
                sortBy: [SortDescriptor(\AgentThread.updatedAt, order: .reverse)]
            )
            recentDescriptor.fetchLimit = 15

            let pinned = (try? context.fetch(pinnedDescriptor)) ?? []
            let recent = (try? context.fetch(recentDescriptor)) ?? []
            let combined = (pinned + recent).filter { !$0.messages.isEmpty }
            return Array(combined.prefix(10)).map { ConversationEntity(thread: $0) }
        }
    }
}

// MARK: - Ask Agent Intent (Background-Capable Direct Model Pass-Through)

struct AskAgentIntent: AppIntent {
    static let title: LocalizedStringResource = "Ask Agent"
    static let description = IntentDescription(
        "Send a direct prompt to your default AI model and return the response.",
        categoryName: "Conversations"
    )
    static let supportedModes: IntentModes = .background

    @Parameter(
        title: "Prompt",
        description: "The question or prompt to send to your default model.",
        requestValueDialog: IntentDialog("What would you like to ask?")
    )
    var prompt: String

    @Parameter(
        title: "Save to Conversation",
        description: "Save this exchange as a conversation thread in Agent.",
        default: true
    )
    var saveToHistory: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Ask Agent \(\.$prompt)") {
            \.$saveToHistory
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw $prompt.needsValueError(IntentDialog("What would you like to ask?"))
        }

        let defaultModelID = UserDefaults.standard.string(forKey: "defaultNewThreadModelID") ?? "apple.on_device"

        let route: ActiveModelRoute = await MainActor.run {
            guard let container = AgentAppBridge.shared.modelContainer else {
                return .onDevice
            }
            let context = ModelContext(container)
            if let runtime = AgentAppBridge.shared.runtime,
               let resolved = runtime.resolveModelRoute(for: defaultModelID, in: context) {
                return resolved
            }
            return .onDevice
        }

        // Direct zero-system-prompt FoundationModels DynamicProfile session
        let profileState = ThreadProfileState(initialRoute: route)
        let profile = AgentDynamicProfile(state: profileState) { _ in }
        let session = LanguageModelSession(profile: profile, history: [])

        let response = try await session.respond(to: trimmed)
        let answer = response.content.trimmingCharacters(in: .whitespacesAndNewlines)

        if saveToHistory {
            await MainActor.run {
                guard let container = AgentAppBridge.shared.modelContainer else { return }
                let context = ModelContext(container)
                let cleanTitle = trimmed
                    .replacingOccurrences(of: "\n", with: " ")
                    .prefix(44)
                let thread = AgentThread(
                    title: String(cleanTitle) + (trimmed.count > 44 ? "…" : ""),
                    profile: defaultModelID == "apple.private_cloud" ? .privateCloud : .onDevice,
                    selectedModelID: defaultModelID
                )
                let userMessage = AgentMessage(role: .user, content: trimmed, thread: thread)
                let assistantMessage = AgentMessage(
                    role: .assistant,
                    content: answer,
                    isStreaming: false,
                    profileName: defaultModelID,
                    thread: thread
                )
                thread.messages.append(userMessage)
                thread.messages.append(assistantMessage)
                thread.updatedAt = Date()
                context.insert(thread)
                try? context.save()
                SpotlightIndexService.shared.index(thread: thread)
            }
        }

        return .result(value: answer, dialog: IntentDialog(stringLiteral: answer))
    }
}

// MARK: - New Conversation Intent

struct NewConversationIntent: AppIntent {
    static let title: LocalizedStringResource = "New Conversation"
    static let description = IntentDescription(
        "Open Agent and start a fresh conversation.",
        categoryName: "Conversations"
    )
    static let supportedModes: IntentModes = .foreground

    @Parameter(title: "Prompt", description: "Optional opening message to send right away.")
    var initialPrompt: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Start a new conversation") {
            \.$initialPrompt
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        AgentAppBridge.shared.runtime?.requestNewConversation(prompt: initialPrompt)
        NSApp.activate()
        return .result()
    }
}

// MARK: - Open Conversation Intent (System OpenIntent for Siri, Shortcuts & Spotlight)

struct OpenConversationIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open Conversation"
    static let description = IntentDescription(
        "Open a saved conversation in Agent.",
        categoryName: "Conversations"
    )
    static let supportedModes: IntentModes = .foreground

    @Parameter(
        title: "Conversation",
        requestValueDialog: IntentDialog("Which conversation would you like to open?")
    )
    var target: ConversationEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Open \(\.$target)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        AgentAppBridge.shared.runtime?.requestOpenThread(id: target.id)
        NSApp.activate()
        return .result()
    }
}

// MARK: - Search Conversations Intent (Spotlight Search Continuation)

struct SearchConversationsIntent: ShowInAppSearchResultsIntent {
    static let title: LocalizedStringResource = "Search Conversations"
    static let description = IntentDescription(
        "Search your saved conversations in Agent.",
        categoryName: "Conversations"
    )
    static let supportedModes: IntentModes = .foreground
    static let searchScopes: [StringSearchScope] = [.general]

    @Parameter(title: "Criteria")
    var criteria: StringSearchCriteria

    @MainActor
    func perform() async throws -> some IntentResult {
        AgentAppBridge.shared.runtime?.requestSidebarSearch(query: criteria.term)
        NSApp.activate()
        return .result()
    }
}

// MARK: - App Shortcuts Provider (Siri & Spotlight Discovery)

nonisolated struct AgentAppShortcuts: AppShortcutsProvider {
    static var shortcutTileColor: ShortcutTileColor { .navy }

    @AppShortcutsBuilder
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: AskAgentIntent(),
            phrases: [
                "Ask \(.applicationName)",
                "Ask a question in \(.applicationName)"
            ],
            shortTitle: "Ask Agent",
            systemImageName: "sparkles"
        )

        AppShortcut(
            intent: NewConversationIntent(),
            phrases: [
                "Start a new conversation in \(.applicationName)",
                "New chat in \(.applicationName)"
            ],
            shortTitle: "New Conversation",
            systemImageName: "square.and.pencil"
        )

        AppShortcut(
            intent: OpenConversationIntent(),
            phrases: [
                "Open a conversation in \(.applicationName)",
                "Open \(\.$target) in \(.applicationName)"
            ],
            shortTitle: "Open Conversation",
            systemImageName: "bubble.left.and.text.bubble.right"
        )
    }
}
