//
//  SpotlightIndexService.swift
//  agent
//

import AppIntents
import CoreSpotlight
import Foundation
import SwiftData
import UniformTypeIdentifiers

/// Native macOS 27 CoreSpotlight indexing service for local conversations.
/// Uses a dedicated named production `CSSearchableIndex` (per Apple CoreSpotlight guidelines),
/// supports `CSSearchableIndexDelegate` on-demand reindexing, and keeps Spotlight in sync
/// with SwiftData thread creation, streaming updates, pinning, and deletion.
@MainActor
final class SpotlightIndexService: NSObject {
    static let shared = SpotlightIndexService()

    static let indexName = "akash.agent.conversations"
    static let domainIdentifier = "akash.agent.threads"
    static let identifierPrefix = "akash.agent.thread."
    static let enabledStorageKey = "spotlightIndexingEnabled"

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

    /// Attaches the SwiftData container for delegate-driven reindexing and runs an initial sync.
    func configure(modelContainer: ModelContainer) {
        self.modelContainer = modelContainer
        guard !hasConfigured else { return }
        hasConfigured = true

        guard isAvailable else { return }
        if isIndexingEnabled {
            Task { @MainActor [weak self] in
                _ = await self?.syncAllThreads()
            }
        }
    }

    static func itemIdentifier(for threadID: UUID) -> String {
        "\(identifierPrefix)\(threadID.uuidString)"
    }

    static func threadID(from itemIdentifier: String) -> UUID? {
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
        let item = makeSearchableItem(from: thread)
        searchableIndex.indexSearchableItems([item]) { _ in }
    }

    func remove(threadID: UUID) {
        guard let searchableIndex else { return }
        let id = Self.itemIdentifier(for: threadID)
        searchableIndex.deleteSearchableItems(withIdentifiers: [id]) { _ in }
    }

    func removeAll() {
        guard let searchableIndex else { return }
        searchableIndex.deleteSearchableItems(withDomainIdentifiers: [Self.domainIdentifier]) { _ in }
    }

    func setIndexingEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: Self.enabledStorageKey)
        guard isAvailable else { return }
        if enabled {
            Task { @MainActor [weak self] in
                _ = await self?.rebuildIndex()
            }
        } else {
            removeAll()
        }
    }

    /// Clears the app's Spotlight domain and reindexes all non-empty conversations from SwiftData.
    @discardableResult
    func rebuildIndex() async -> Int {
        guard let searchableIndex, isIndexingEnabled else { return 0 }
        await withCheckedContinuation { continuation in
            searchableIndex.deleteSearchableItems(withDomainIdentifiers: [Self.domainIdentifier]) { _ in
                continuation.resume()
            }
        }
        return await syncAllThreads()
    }

    /// Indexes all non-empty persisted threads without wiping existing entries first.
    @discardableResult
    func syncAllThreads() async -> Int {
        guard let searchableIndex, isIndexingEnabled, let container = modelContainer else { return 0 }
        let context = ModelContext(container)
        let descriptor = FetchDescriptor<AgentThread>(
            sortBy: [SortDescriptor(\AgentThread.updatedAt, order: .reverse)]
        )
        guard let threads = try? context.fetch(descriptor) else { return 0 }

        let items = threads
            .filter { !$0.messages.isEmpty }
            .map { makeSearchableItem(from: $0) }

        guard !items.isEmpty else { return 0 }

        await withCheckedContinuation { continuation in
            searchableIndex.indexSearchableItems(items) { _ in
                continuation.resume()
            }
        }
        return items.count
    }

    // MARK: - Attribute Set Construction

    private func makeSearchableItem(from thread: AgentThread) -> CSSearchableItem {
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

        var keywords: [String] = ["Agent", "Conversation", "AI"]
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

        if let firstImage = messages.flatMap(\.attachments).first,
           let cgImage = firstImage.cgImage,
           let thumbData = ImageAttachmentCodec.encodeThumbnailJPEG(cgImage) {
            attributes.thumbnailData = thumbData
        }

        // Associate the corresponding IndexedEntity so CoreSpotlight, Siri 2.0,
        // and Apple Intelligence share one unified entity identity.
        let entity = ConversationEntity(thread: thread)
        attributes.associateAppEntity(entity)

        let item = CSSearchableItem(
            uniqueIdentifier: Self.itemIdentifier(for: thread.id),
            domainIdentifier: Self.domainIdentifier,
            attributeSet: attributes
        )
        item.expirationDate = .distantFuture
        return item
    }

    private func makeSnippet(from messages: [AgentMessage]) -> String {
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

    private func makeTranscriptText(from messages: [AgentMessage]) -> String {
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

// MARK: - CSSearchableIndexDelegate (On-Demand System Reindexing)

extension SpotlightIndexService: CSSearchableIndexDelegate {
    nonisolated func searchableIndex(
        _ searchableIndex: CSSearchableIndex,
        reindexAllSearchableItemsWithAcknowledgementHandler acknowledgementHandler: @escaping () -> Void
    ) {
        Task { @MainActor in
            defer { acknowledgementHandler() }
            guard self.isIndexingEnabled else { return }
            _ = await self.syncAllThreads()
        }
    }

    nonisolated func searchableIndex(
        _ searchableIndex: CSSearchableIndex,
        reindexSearchableItemsWithIdentifiers identifiers: [String],
        acknowledgementHandler: @escaping () -> Void
    ) {
        Task { @MainActor in
            defer { acknowledgementHandler() }
            guard self.isIndexingEnabled, let container = self.modelContainer else { return }

            let targetIDs = Set(identifiers.compactMap { Self.threadID(from: $0) })
            guard !targetIDs.isEmpty else { return }

            let targetIDList = Array(targetIDs)
            let context = ModelContext(container)
            let descriptor = FetchDescriptor<AgentThread>(
                predicate: #Predicate<AgentThread> { targetIDList.contains($0.id) }
            )
            guard let threads = try? context.fetch(descriptor) else { return }

            let matchedThreads = threads.filter { !$0.messages.isEmpty }
            let existingIDs = Set(matchedThreads.map { Self.itemIdentifier(for: $0.id) })
            let staleIdentifiers = identifiers.filter { !existingIDs.contains($0) }

            if !staleIdentifiers.isEmpty {
                await withCheckedContinuation { continuation in
                    searchableIndex.deleteSearchableItems(withIdentifiers: staleIdentifiers) { _ in
                        continuation.resume()
                    }
                }
            }

            let items = matchedThreads.map { self.makeSearchableItem(from: $0) }
            guard !items.isEmpty else { return }

            await withCheckedContinuation { continuation in
                searchableIndex.indexSearchableItems(items) { _ in
                    continuation.resume()
                }
            }
        }
    }
}
