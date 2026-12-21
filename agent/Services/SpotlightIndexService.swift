//
//  SpotlightIndexService.swift
//  agent
//

import AppIntents
import CoreSpotlight
import Foundation
import SwiftData
import UniformTypeIdentifiers

/// Background SwiftData `@ModelActor` for CoreSpotlight indexing so full-database fetches,
/// transcript extraction, and JPEG thumbnail encoding never block `@MainActor`.
@ModelActor
private actor SpotlightSwiftDataIndexer {
    func buildAllSearchableItems() -> [CSSearchableItem] {
        let descriptor = FetchDescriptor<AgentThread>(
            sortBy: [SortDescriptor(\AgentThread.updatedAt, order: .reverse)]
        )
        guard let threads = try? modelContext.fetch(descriptor) else { return [] }
        return threads
            .filter { !$0.messages.isEmpty }
            .map { SpotlightItemBuilder.makeSearchableItem(from: $0) }
    }

    func buildSearchableItems(for threadIDs: [UUID]) -> (items: [CSSearchableItem], existingItemIDs: Set<String>) {
        let descriptor = FetchDescriptor<AgentThread>(
            predicate: #Predicate<AgentThread> { threadIDs.contains($0.id) }
        )
        guard let threads = try? modelContext.fetch(descriptor) else {
            return ([], [])
        }
        let matched = threads.filter { !$0.messages.isEmpty }
        let existingIDs = Set(matched.map { SpotlightIndexService.itemIdentifier(for: $0.id) })
        let items = matched.map { SpotlightItemBuilder.makeSearchableItem(from: $0) }
        return (items, existingIDs)
    }
}

/// Pure, nonisolated builder for `CSSearchableItem` usable from both `@MainActor` (incremental)
/// and `@ModelActor` (background full/delegate reindex).
private nonisolated enum SpotlightItemBuilder {
    static func makeSearchableItem(from thread: AgentThread) -> CSSearchableItem {
        let attributes = CSSearchableItemAttributeSet(contentType: .text)
        let messages = thread.sortedMessages
        let cleanTitle = thread.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = cleanTitle.isEmpty ? "Conversation" : cleanTitle

        attributes.title = resolvedTitle
        attributes.displayName = resolvedTitle
        attributes.contentCreationDate = thread.createdAt
        attributes.contentModificationDate = thread.updatedAt
        attributes.lastUsedDate = thread.updatedAt
        attributes.userCreated = NSNumber(value: true)
        attributes.contentDescription = makeSnippet(from: messages)
        attributes.textContent = makeTranscriptText(from: messages)

        var keywords: [String] = ["Silicon", "Conversation", "AI"]
        if thread.selectedModelID == "apple.on_device" {
            keywords.append("Apple On-Device")
        } else if thread.selectedModelID == "apple.private_cloud" {
            keywords.append("Apple Private Cloud")
        } else if let modelName = thread.selectedModelID.components(separatedBy: "::").last, !modelName.isEmpty {
            keywords.append(modelName)
        }
        if thread.isPinned {
            keywords.append("Pinned")
        }
        attributes.keywords = keywords

        if let firstImage = messages.flatMap(\.attachments).first(where: \.isImage),
           let cgImage = firstImage.cgImage,
           let thumbData = ImageAttachmentCodec.encodeThumbnailJPEG(cgImage) {
            attributes.thumbnailData = thumbData
        }

        // Associate the corresponding IndexedEntity so CoreSpotlight, Siri 2.0,
        // and Apple Intelligence share one unified entity identity.
        let entity = ConversationEntity(thread: thread)
        attributes.associateAppEntity(entity)

        let item = CSSearchableItem(
            uniqueIdentifier: SpotlightIndexService.itemIdentifier(for: thread.id),
            domainIdentifier: SpotlightIndexService.domainIdentifier,
            attributeSet: attributes
        )
        item.expirationDate = .distantFuture
        return item
    }

    private static func makeSnippet(from messages: [AgentMessage]) -> String {
        let latestText = messages
            .reversed()
            .first(where: { !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?
            .content ?? ""

        let normalized = latestText
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let countLabel = messages.count == 1 ? "1 message" : "\(messages.count) messages"
        guard !normalized.isEmpty else { return countLabel }

        let clipped = normalized.count > 220
            ? String(normalized.prefix(220)) + "…"
            : normalized
        return "\(countLabel) · \(clipped)"
    }

    private static func makeTranscriptText(from messages: [AgentMessage]) -> String {
        var buffer = ""
        let maxCharacters = 32_000

        for message in messages {
            let trimmed = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let prefix = message.role == .user ? "User: " : "Assistant: "
            let line = prefix + trimmed + "\n"
            if buffer.count + line.count > maxCharacters {
                let remaining = max(0, maxCharacters - buffer.count)
                buffer.append(contentsOf: line.prefix(remaining))
                break
            }
            buffer.append(line)
        }
        return buffer
    }
}

/// Native macOS 27 CoreSpotlight indexing service for local conversations.
/// Uses a dedicated named production `CSSearchableIndex` (per Apple CoreSpotlight guidelines),
/// runs bulk/delegate SwiftData indexing off `@MainActor` via `@ModelActor`, and keeps Spotlight
/// in sync incrementally on thread creation, streaming completion, pinning, and deletion.
@MainActor
final class SpotlightIndexService: NSObject {
    static let shared = SpotlightIndexService()

    nonisolated static let indexName = "akash.silicon.conversations"
    nonisolated static let domainIdentifier = "akash.silicon.threads"
    nonisolated static let identifierPrefix = "akash.silicon.thread."
    static let enabledStorageKey = "spotlightIndexingEnabled"
    private static let initialSyncDoneKey = "spotlightInitialSyncDone_v1"

    private let searchableIndex: CSSearchableIndex?
    private var modelContainer: ModelContainer?
    private var hasConfigured = false

    private override init() {
        if CSSearchableIndex.isIndexingAvailable() {
            self.searchableIndex = CSSearchableIndex(name: Self.indexName)
        } else {
            self.searchableIndex = nil
        }
        super.init()
        self.searchableIndex?.indexDelegate = self
    }

    var isAvailable: Bool {
        searchableIndex != nil
    }

    var isIndexingEnabled: Bool {
        if UserDefaults.standard.object(forKey: Self.enabledStorageKey) == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: Self.enabledStorageKey)
    }

    /// Attaches the SwiftData container for delegate-driven reindexing and runs a one-time
    /// background initial sync (incremental updates handle all subsequent changes).
    func configure(modelContainer: ModelContainer) {
        self.modelContainer = modelContainer
        guard !hasConfigured else { return }
        hasConfigured = true

        guard isAvailable, isIndexingEnabled else { return }
        if !UserDefaults.standard.bool(forKey: Self.initialSyncDoneKey) {
            Task(priority: .utility) { [weak self] in
                guard let self else { return }
                _ = await self.syncAllThreads()
                UserDefaults.standard.set(true, forKey: Self.initialSyncDoneKey)
            }
        }
    }

    nonisolated static func itemIdentifier(for threadID: UUID) -> String {
        "\(identifierPrefix)\(threadID.uuidString)"
    }

    nonisolated static func threadID(from itemIdentifier: String) -> UUID? {
        guard itemIdentifier.hasPrefix(identifierPrefix) else { return nil }
        let raw = String(itemIdentifier.dropFirst(identifierPrefix.count))
        return UUID(uuidString: raw)
    }

    // MARK: - Incremental Updates

    func index(thread: AgentThread) {
        guard let searchableIndex, isIndexingEnabled else { return }
        guard !thread.messages.isEmpty else {
            remove(threadID: thread.id)
            return
        }
        let item = SpotlightItemBuilder.makeSearchableItem(from: thread)
        Task(priority: .utility) {
            try? await searchableIndex.indexSearchableItems([item])
        }
    }

    func remove(threadID: UUID) {
        guard let searchableIndex else { return }
        let id = Self.itemIdentifier(for: threadID)
        Task(priority: .utility) {
            try? await searchableIndex.deleteSearchableItems(withIdentifiers: [id])
        }
    }

    func removeAll() {
        guard let searchableIndex else { return }
        Task(priority: .utility) {
            try? await searchableIndex.deleteSearchableItems(withDomainIdentifiers: [Self.domainIdentifier])
        }
    }

    func setIndexingEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: Self.enabledStorageKey)
        guard isAvailable else { return }
        if enabled {
            Task(priority: .utility) { [weak self] in
                _ = await self?.rebuildIndex()
            }
        } else {
            UserDefaults.standard.set(false, forKey: Self.initialSyncDoneKey)
            removeAll()
        }
    }

    /// Clears the app's Spotlight domain and reindexes all non-empty conversations off `@MainActor`.
    @discardableResult
    func rebuildIndex() async -> Int {
        guard let searchableIndex, isIndexingEnabled else { return 0 }
        try? await searchableIndex.deleteSearchableItems(withDomainIdentifiers: [Self.domainIdentifier])
        let count = await syncAllThreads()
        UserDefaults.standard.set(true, forKey: Self.initialSyncDoneKey)
        return count
    }

    /// Indexes all non-empty persisted threads off `@MainActor` using a SwiftData `@ModelActor`.
    @discardableResult
    func syncAllThreads() async -> Int {
        guard let searchableIndex, isIndexingEnabled, let container = modelContainer else { return 0 }
        let indexer = SpotlightSwiftDataIndexer(modelContainer: container)
        let items = await indexer.buildAllSearchableItems()
        guard !items.isEmpty else { return 0 }

        try? await searchableIndex.indexSearchableItems(items)
        return items.count
    }
}

// MARK: - CSSearchableIndexDelegate (On-Demand System Reindexing)

extension SpotlightIndexService: CSSearchableIndexDelegate {
    nonisolated func searchableIndex(
        _ searchableIndex: CSSearchableIndex,
        reindexAllSearchableItemsWithAcknowledgementHandler acknowledgementHandler: @escaping () -> Void
    ) {
        Task(priority: .utility) {
            defer { acknowledgementHandler() }
            let enabled = await MainActor.run { self.isIndexingEnabled }
            guard enabled else { return }
            _ = await self.syncAllThreads()
        }
    }

    nonisolated func searchableIndex(
        _ searchableIndex: CSSearchableIndex,
        reindexSearchableItemsWithIdentifiers identifiers: [String],
        acknowledgementHandler: @escaping () -> Void
    ) {
        Task(priority: .utility) {
            defer { acknowledgementHandler() }
            let (enabled, container) = await MainActor.run { (self.isIndexingEnabled, self.modelContainer) }
            guard enabled, let container else { return }

            let targetIDs = Array(Set(identifiers.compactMap { Self.threadID(from: $0) }))
            guard !targetIDs.isEmpty else { return }

            let indexer = SpotlightSwiftDataIndexer(modelContainer: container)
            let (items, existingIDs) = await indexer.buildSearchableItems(for: targetIDs)
            let staleIdentifiers = identifiers.filter { !existingIDs.contains($0) }

            if !staleIdentifiers.isEmpty {
                try? await searchableIndex.deleteSearchableItems(withIdentifiers: staleIdentifiers)
            }
            guard !items.isEmpty else { return }
            try? await searchableIndex.indexSearchableItems(items)
        }
    }
}
