//
//  SettingsView.swift
//  agent
//

import AppKit
import CoreAI
import Foundation
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

enum SettingsPaneID: String, CaseIterable, Identifiable {
    case general = "general"
    case appearance = "appearance"
    case providers = "providers"
    case mcp = "mcp"
    case coreAI = "core_ai"
    case privacy = "privacy"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "General"
        case .appearance: return "Appearance"
        case .providers: return "Providers"
        case .mcp: return "MCP Servers"
        case .coreAI: return "Core AI"
        case .privacy: return "Privacy & Data"
        }
    }

    var systemImage: String {
        switch self {
        case .general: return "slider.horizontal.3"
        case .appearance: return "paintbrush"
        case .providers: return "cpu"
        case .mcp: return "puzzlepiece.extension"
        case .coreAI: return "memorychip"
        case .privacy: return "lock.shield"
        }
    }

    var searchKeywords: [String] {
        switch self {
        case .general: return ["general", "default", "model", "thinking", "reasoning", "direct", "spotlight", "search", "index"]
        case .appearance: return ["appearance", "theme", "dark", "light", "font", "text", "size", "code"]
        case .providers: return ["providers", "api", "key", "claude", "anthropic", "gemini", "google", "openai", "gpt", "ollama", "lm studio", "mlx", "openrouter", "groq", "deepseek", "custom", "endpoint", "models"]
        case .mcp: return ["mcp", "model context protocol", "servers", "tools", "stdio", "http", "github", "postgres", "linear", "figma", "plugin", "extension"]
        case .coreAI: return ["core ai", "coreai", "aimodel", "aimodelc", "neural engine", "apple silicon", "local", "specialize", "cache"]
        case .privacy: return ["privacy", "data", "keychain", "security", "system prompt", "history", "clear"]
        }
    }
}

/// Native macOS 27 Settings scene window (`⌘,`) with searchable left rail and detail panes.
struct SettingsView: View {
    @Environment(AgentRuntime.self) private var runtime
    @Environment(\.openURL) private var openURL

    @State private var selectedPane: SettingsPaneID = .providers
    @State private var searchText: String = ""
    @State private var isHoveringKeychain: Bool = false

    private var matchingPanes: [SettingsPaneID] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return SettingsPaneID.allCases }
        return SettingsPaneID.allCases.filter { pane in
            pane.title.localizedCaseInsensitiveContains(query) ||
            pane.searchKeywords.contains { $0.contains(query) }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            leftRail

            Divider()
                .opacity(0.55)

            Group {
                switch selectedPane {
                case .general:
                    GeneralSettingsPane()
                case .appearance:
                    AppearanceSettingsPane()
                case .providers:
                    ProvidersSettingsPane()
                case .mcp:
                    MCPSettingsPane()
                case .coreAI:
                    CoreAISettingsPane()
                case .privacy:
                    PrivacySettingsPane()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(nsColor: .underPageBackgroundColor))
        }
        .frame(width: 860, height: 600)
        .background(Color(nsColor: .underPageBackgroundColor))
        .onAppear {
            if let initial = SettingsPaneID(rawValue: runtime.settingsSelectedTab) {
                selectedPane = initial
            }
        }
        .onChange(of: runtime.settingsSelectedTab) { _, newTab in
            if let target = SettingsPaneID(rawValue: newTab) {
                selectedPane = target
            }
        }
        .onChange(of: matchingPanes) { _, newList in
            if !newList.contains(selectedPane), let first = newList.first {
                selectedPane = first
            }
        }
    }

    private var leftRail: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Native macOS 27 Liquid Glass Capsule search field
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.secondary)

                TextField("Search", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))

                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12.5))
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 34)
            .glassEffect(.clear.interactive(), in: Capsule())
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 10)

            // Navigation items
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 2) {
                    let group1 = matchingPanes.filter { $0 == .general || $0 == .appearance }
                    let group2 = matchingPanes.filter { $0 == .providers || $0 == .mcp || $0 == .coreAI }
                    let group3 = matchingPanes.filter { $0 == .privacy }

                    ForEach(group1) { pane in
                        railButton(for: pane)
                    }

                    if !group1.isEmpty && !group2.isEmpty {
                        Divider()
                            .opacity(0.5)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                    }

                    ForEach(group2) { pane in
                        railButton(for: pane)
                    }

                    if (!group1.isEmpty || !group2.isEmpty) && !group3.isEmpty {
                        Divider()
                            .opacity(0.5)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                    }

                    ForEach(group3) { pane in
                        railButton(for: pane)
                    }
                }
                .padding(.horizontal, 10)
            }

            Spacer(minLength: 8)

            // Quiet bottom utility link
            Button {
                let url = URL(fileURLWithPath: "/System/Applications/Utilities/Keychain Access.app")
                openURL(url)
            } label: {
                HStack {
                    Text("Keychain Access")
                        .font(.system(size: 12.5, weight: .regular))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isHoveringKeychain ? Color.primary.opacity(0.05) : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { isHoveringKeychain = $0 }
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
        }
        .frame(width: 212)
        .background(Color.primary.opacity(0.018))
    }

    private func railButton(for pane: SettingsPaneID) -> some View {
        let isSelected = selectedPane == pane
        return Button {
            selectedPane = pane
            runtime.settingsSelectedTab = pane.rawValue
        } label: {
            HStack(spacing: 10) {
                Image(systemName: pane.systemImage)
                    .font(.system(size: 13.5, weight: .regular))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .frame(width: 18)

                Text(pane.title)
                    .font(.system(size: 13.5, weight: isSelected ? .medium : .regular))
                    .foregroundStyle(isSelected ? .primary : .secondary)

                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? Color.primary.opacity(0.075) : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Shared Flat Row Primitives (Claude Desktop / macOS 27 HIG)

private struct SettingsSectionHeader: View {
    let title: String
    var trailing: AnyView? = nil

    var body: some View {
        HStack(alignment: .center) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.primary)

            Spacer()

            if let trailing {
                trailing
            }
        }
        .padding(.bottom, 6)
    }
}

private struct SettingsInlineBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(
                Capsule()
                    .fill(Color.primary.opacity(0.06))
            )
    }
}

private struct SettingsActionPillButton: View {
    let title: String
    var role: ButtonRole? = nil
    let action: () -> Void

    var body: some View {
        Button(role: role, action: action) {
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .controlSize(.regular)
    }
}

/// Native macOS 27 morphing Liquid Glass segmented control using GlassEffectContainer + glassEffectID.
private struct SettingsSegmentedControl<Option: Identifiable & Hashable>: View {
    let options: [Option]
    @Binding var selection: Option
    let titleFor: (Option) -> String

    @Namespace private var glassNamespace

    var body: some View {
        GlassEffectContainer(spacing: 4) {
            HStack(spacing: 2) {
                ForEach(options) { option in
                    let isSelected = selection == option
                    Button {
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                            selection = option
                        }
                    } label: {
                        Text(titleFor(option))
                            .font(.system(size: 12.5, weight: isSelected ? .medium : .regular))
                            .foregroundStyle(isSelected ? .primary : .secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5.5)
                            .contentShape(Capsule())
                            .glassEffect(isSelected ? .regular.interactive() : .identity, in: Capsule())
                            .glassEffectID(isSelected ? "active-segment" : "segment-\(option.id)", in: glassNamespace)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(
                Capsule()
                    .fill(Color.primary.opacity(0.055))
            )
        }
    }
}

// MARK: - Providers Settings Pane (Searchable 200+ Provider Directory + Progressive Disclosure)

private enum ProviderRoute: Hashable {
    case provider(UUID)
}

private struct ProvidersSettingsPane: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \CustomProvider.createdAt, order: .forward) private var providers: [CustomProvider]

    @State private var catalogStore = ProviderCatalogStore.shared
    @State private var activeRoute: ProviderRoute?
    @State private var showingAddCustomSheet: Bool = false
    @State private var searchQuery: String = ""
    @State private var selectedCategory: ProviderCategory? = nil
    @Namespace private var categoryGlassNamespace

    private struct UnifiedProviderRowItem: Identifiable {
        let id: String
        let catalogEntry: ProviderCatalogEntry?
        let existingProvider: CustomProvider?
        let isConnected: Bool
        let sortDate: Date
    }

    private func isProviderConnected(_ provider: CustomProvider) -> Bool {
        if provider.kind.requiresAPIKey {
            return provider.hasStoredAPIKey
        }
        return !provider.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && provider.isReadyForUse
    }

    /// Single unified directory: recently configured/connected providers float to the top
    /// (newest first), followed by all remaining providers in their natural catalog order.
    private var unifiedProviderRows: [UnifiedProviderRowItem] {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        var matchedProviderIDs: Set<UUID> = []
        var connectedItems: [UnifiedProviderRowItem] = []
        var unconnectedItems: [UnifiedProviderRowItem] = []

        for entry in catalogStore.entries {
            if let selectedCategory, entry.category != selectedCategory {
                continue
            }
            let existing = findExistingProvider(for: entry)
            if let existing {
                matchedProviderIDs.insert(existing.id)
            }
            let matchesSearch = entry.matches(query: trimmed) || (existing.map {
                $0.name.localizedCaseInsensitiveContains(trimmed) ||
                $0.baseURL.localizedCaseInsensitiveContains(trimmed)
            } ?? false)
            guard matchesSearch else { continue }

            let connected = existing.map { isProviderConnected($0) } ?? false
            let item = UnifiedProviderRowItem(
                id: "catalog.\(entry.id)",
                catalogEntry: entry,
                existingProvider: existing,
                isConnected: connected,
                sortDate: existing?.createdAt ?? .distantPast
            )
            if connected {
                connectedItems.append(item)
            } else {
                unconnectedItems.append(item)
            }
        }

        // Include any custom user-added URL providers not present in the catalog
        if selectedCategory == nil || selectedCategory == .local {
            for provider in providers where !matchedProviderIDs.contains(provider.id) {
                if selectedCategory == .local && !provider.isLocalEndpoint { continue }
                let matchesSearch = trimmed.isEmpty ||
                    provider.name.localizedCaseInsensitiveContains(trimmed) ||
                    provider.baseURL.localizedCaseInsensitiveContains(trimmed)
                guard matchesSearch else { continue }

                let connected = isProviderConnected(provider)
                let item = UnifiedProviderRowItem(
                    id: "custom.\(provider.id.uuidString)",
                    catalogEntry: nil,
                    existingProvider: provider,
                    isConnected: connected,
                    sortDate: provider.createdAt
                )
                if connected {
                    connectedItems.append(item)
                } else {
                    unconnectedItems.insert(item, at: 0)
                }
            }
        }

        // Most recently configured/connected providers first
        connectedItems.sort { $0.sortDate > $1.sortDate }
        return connectedItems + unconnectedItems
    }

    var body: some View {
        Group {
            if let route = activeRoute {
                switch route {
                case .provider(let id):
                    if let target = providers.first(where: { $0.id == id }) {
                        ProviderDetailPane(
                            provider: target,
                            onBack: { activeRoute = nil },
                            onDelete: target.kind == .custom ? {
                                KeychainService.delete(for: target.keychainAccount)
                                modelContext.delete(target)
                                try? modelContext.save()
                                activeRoute = nil
                            } : nil
                        )
                    } else {
                        Color.clear.onAppear { activeRoute = nil }
                    }
                }
            } else {
                providersDirectory
            }
        }
        .task {
            await catalogStore.syncIfNeeded()
        }
    }

    private var providersDirectory: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Sticky Liquid Glass Search + Category Filter Bar
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.secondary)

                        TextField(
                            "Search \(catalogStore.entries.count) providers (Claude, OpenRouter, DeepSeek, Ollama…)",
                            text: $searchQuery
                        )
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))

                        if catalogStore.isSyncing {
                            ProgressView()
                                .controlSize(.mini)
                        }

                        if !searchQuery.isEmpty {
                            Button {
                                searchQuery = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 12.5))
                                    .symbolRenderingMode(.hierarchical)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 34)
                    .glassEffect(.clear.interactive(), in: Capsule())

                    SettingsActionPillButton(title: "Custom URL") {
                        showingAddCustomSheet = true
                    }
                }

                // Category filter chips
                ScrollView(.horizontal, showsIndicators: false) {
                    GlassEffectContainer(spacing: 6) {
                        HStack(spacing: 6) {
                            categoryChip(title: "All (\(catalogStore.entries.count))", category: nil)
                            ForEach(ProviderCategory.allCases) { category in
                                categoryChip(title: category.shortTitle, category: category)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 18)
            .padding(.bottom, 12)

            Divider().opacity(0.45)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    let rows = unifiedProviderRows

                    SettingsSectionHeader(
                        title: selectedCategory?.title ?? "All providers",
                        trailing: AnyView(
                            HStack(spacing: 6) {
                                if catalogStore.hasSyncedRemote {
                                    SettingsInlineBadge(text: "Live registry")
                                }
                                SettingsInlineBadge(text: "\(rows.count)")
                            }
                        )
                    )
                    .padding(.top, 18)

                    if rows.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 20))
                                .foregroundStyle(.tertiary)
                            Text("No providers matching \"\(searchQuery)\"")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.secondary)
                            SettingsActionPillButton(title: "Add custom OpenAI-compatible URL") {
                                showingAddCustomSheet = true
                            }
                            .padding(.top, 4)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 36)
                    } else {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, item in
                            if item.isConnected, let provider = item.existingProvider {
                                ConnectedProviderFlatRow(
                                    provider: provider,
                                    onManage: {
                                        activeRoute = .provider(provider.id)
                                    },
                                    onToggleEnabled: { newValue in
                                        provider.isEnabled = newValue
                                        try? modelContext.save()
                                    }
                                )
                            } else if let entry = item.catalogEntry {
                                CatalogProviderFlatRow(
                                    entry: entry,
                                    existingProvider: item.existingProvider,
                                    onAction: {
                                        let target = ensureProvider(for: entry)
                                        activeRoute = .provider(target.id)
                                    }
                                )
                            } else if let provider = item.existingProvider {
                                ConnectedProviderFlatRow(
                                    provider: provider,
                                    onManage: {
                                        activeRoute = .provider(provider.id)
                                    },
                                    onToggleEnabled: { newValue in
                                        provider.isEnabled = newValue
                                        try? modelContext.save()
                                    }
                                )
                            }

                            if index < rows.count - 1 {
                                Divider().opacity(0.4)
                            }
                        }
                    }
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 24)
            }
            .scrollEdgeEffectStyle(.soft, for: .vertical)
        }
        .sheet(isPresented: $showingAddCustomSheet) {
            AddCustomProviderSheet { created in
                modelContext.insert(created)
                try? modelContext.save()
                activeRoute = .provider(created.id)
            }
        }
    }

    private func categoryChip(title: String, category: ProviderCategory?) -> some View {
        let isSelected = selectedCategory == category
        return Button {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                selectedCategory = category
            }
        } label: {
            Text(title)
                .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? .primary : .secondary)
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .contentShape(Capsule())
                .glassEffect(isSelected ? .regular.interactive() : .identity, in: Capsule())
                .glassEffectID(isSelected ? "active-category" : "cat-\(category?.id ?? "all")", in: categoryGlassNamespace)
        }
        .buttonStyle(.plain)
        .background(
            Capsule()
                .fill(isSelected ? Color.clear : Color.primary.opacity(0.05))
        )
    }

    private func findExistingProvider(for entry: ProviderCatalogEntry) -> CustomProvider? {
        if entry.kind != .custom {
            return providers.first(where: { $0.kind == entry.kind })
        }
        return providers.first(where: {
            $0.catalogID == entry.id ||
            $0.name.caseInsensitiveCompare(entry.name) == .orderedSame ||
            (!entry.baseURL.isEmpty && $0.baseURL.caseInsensitiveCompare(entry.baseURL) == .orderedSame)
        })
    }

    private func ensureProvider(for entry: ProviderCatalogEntry) -> CustomProvider {
        if let existing = findExistingProvider(for: entry) {
            if existing.catalogID.isEmpty {
                existing.catalogID = entry.id
                try? modelContext.save()
            }
            return existing
        }
        let created = CustomProvider(
            name: entry.name,
            kind: entry.kind,
            baseURL: entry.baseURL,
            modelIdentifier: entry.defaultModel,
            isEnabled: true,
            catalogID: entry.id
        )
        modelContext.insert(created)
        try? modelContext.save()
        return created
    }
}

private struct ConnectedProviderFlatRow: View {
    let provider: CustomProvider
    let onManage: () -> Void
    let onToggleEnabled: (Bool) -> Void

    private var activeModelsCount: Int {
        provider.effectiveActiveModelIDs.count
    }

    private var subtitleText: String {
        let models = provider.effectiveActiveModelIDs
        if models.isEmpty {
            return provider.baseURL.isEmpty ? provider.kind.vendorSubtitle : provider.baseURL
        }
        let preview = models.prefix(2).joined(separator: ", ")
        return models.count > 2 ? "\(preview) +\(models.count - 2) more" : preview
    }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            ProviderLogoView(provider: provider, size: 19)
                .frame(width: 24, height: 24)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(provider.name.isEmpty ? provider.kind.displayName : provider.name)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.primary)

                    if provider.isLocalEndpoint {
                        SettingsInlineBadge(text: "Local")
                    } else if activeModelsCount > 0 {
                        SettingsInlineBadge(text: activeModelsCount == 1 ? "1 model" : "\(activeModelsCount) models")
                    }
                }

                Text(subtitleText)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 16)

            SettingsActionPillButton(title: "Manage", action: onManage)

            Toggle("", isOn: Binding(
                get: { provider.isEnabled },
                set: { onToggleEnabled($0) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
        }
        .padding(.vertical, 12)
    }
}

private struct CatalogProviderFlatRow: View {
    let entry: ProviderCatalogEntry
    let existingProvider: CustomProvider?
    let onAction: () -> Void

    private var isConnected: Bool {
        guard let existingProvider else { return false }
        if existingProvider.kind.requiresAPIKey {
            return existingProvider.hasStoredAPIKey
        }
        return existingProvider.isReadyForUse
    }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            ProviderLogoView(entry: entry, size: 19)
                .frame(width: 24, height: 24)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(entry.name)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if isConnected {
                        SettingsInlineBadge(text: "Connected")
                    } else if entry.isLocal {
                        SettingsInlineBadge(text: "Local")
                    }
                }

                Text(entry.subtitle)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 16)

            SettingsActionPillButton(title: isConnected ? "Manage" : "Connect", action: onAction)
        }
        .padding(.vertical, 11)
    }
}

// MARK: - Progressive Disclosure Provider Detail Pane

private struct ProviderDetailPane: View {
    @Environment(\.modelContext) private var modelContext
    @Bindable var provider: CustomProvider
    let onBack: () -> Void
    let onDelete: (() -> Void)?

    @State private var apiKey: String = ""
    @State private var revealKey: Bool = false
    @State private var customModelDraft: String = ""
    @State private var showBaseURLOverride: Bool = false
    @State private var isTesting: Bool = false
    @State private var connectionMessage: String?
    @State private var connectionSucceeded: Bool = false
    @State private var modelSearch: String = ""

    private var allKnownModels: [String] {
        var seen = Set<String>()
        var combined: [String] = []
        for id in provider.enabledModels where seen.insert(id).inserted {
            combined.append(id)
        }
        if !provider.modelIdentifier.isEmpty, seen.insert(provider.modelIdentifier).inserted {
            combined.append(provider.modelIdentifier)
        }
        for id in provider.discoveredModels where seen.insert(id).inserted {
            combined.append(id)
        }
        let query = modelSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return combined }
        return combined.filter { $0.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                // Back breadcrumb + header
                VStack(alignment: .leading, spacing: 14) {
                    Button(action: onBack) {
                        Label("Providers", systemImage: "chevron.left")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)

                    HStack(spacing: 12) {
                        ProviderLogoView(provider: provider, size: 22)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(provider.name.isEmpty ? provider.kind.displayName : provider.name)
                                .font(.system(size: 17, weight: .semibold))
                            Text(provider.kind.vendorSubtitle)
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        if provider.hasStoredAPIKey && provider.kind != .custom {
                            SettingsActionPillButton(title: "Disconnect", role: .destructive) {
                                KeychainService.delete(for: provider.keychainAccount)
                                apiKey = ""
                                connectionSucceeded = false
                                connectionMessage = "Disconnected"
                            }
                        } else if let onDelete {
                            SettingsActionPillButton(title: "Remove", role: .destructive, action: onDelete)
                        }
                    }
                }

                Divider().opacity(0.45)

                // Credentials & Endpoint section
                VStack(alignment: .leading, spacing: 0) {
                    SettingsSectionHeader(title: "Connection")

                    if provider.kind == .custom {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Display name")
                                    .font(.system(size: 13.5, weight: .medium))
                                Text("Shown in the model selector")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 20)
                            TextField("Ollama", text: $provider.name)
                                .textFieldStyle(.plain)
                                .font(.system(size: 13))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .frame(width: 260)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(Color.primary.opacity(0.055))
                                )
                        }
                        .padding(.vertical, 12)

                        Divider().opacity(0.45)
                    }

                    // API Key row
                    HStack(alignment: .center, spacing: 16) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text("API key")
                                    .font(.system(size: 13.5, weight: .medium))
                                SettingsInlineBadge(text: "Keychain")
                            }
                            Text(provider.kind.requiresAPIKey
                                 ? "Stored encrypted in macOS Keychain on this device."
                                 : "Optional for local servers like Ollama or LM Studio.")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }

                        Spacer(minLength: 16)

                        HStack(spacing: 6) {
                            Group {
                                if revealKey {
                                    TextField("sk-…", text: $apiKey)
                                } else {
                                    SecureField("Paste API key", text: $apiKey)
                                }
                            }
                            .textFieldStyle(.plain)
                            .font(.system(size: 12.5, design: .monospaced))

                            Button {
                                withAnimation(.snappy(duration: 0.18)) { revealKey.toggle() }
                            } label: {
                                Image(systemName: revealKey ? "eye.slash" : "eye")
                                    .font(.system(size: 12))
                                    .contentTransition(.symbolEffect(.replace.magic(fallback: .downUp.byLayer)))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6.5)
                        .frame(width: 260)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color.primary.opacity(0.055))
                        )
                    }
                    .padding(.vertical, 12)

                    if provider.kind == .custom || showBaseURLOverride {
                        Divider().opacity(0.45)

                        HStack(alignment: .center, spacing: 16) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Base URL")
                                    .font(.system(size: 13.5, weight: .medium))
                                Text("Expects /models and chat completions endpoints")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 16)
                            TextField("https://…/v1", text: $provider.baseURL)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12.5, design: .monospaced))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6.5)
                                .frame(width: 260)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(Color.primary.opacity(0.055))
                                )
                        }
                        .padding(.vertical, 12)
                    }

                    Divider().opacity(0.45)

                    // Action bar: Verify & Fetch + Save
                    HStack(spacing: 10) {
                        if provider.kind != .custom && !showBaseURLOverride {
                            Button("Custom base URL…") {
                                withAnimation(.snappy) { showBaseURLOverride = true }
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                        }

                        if let connectionMessage {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(connectionSucceeded ? Color.green : Color.red)
                                    .frame(width: 6, height: 6)
                                Text(connectionMessage)
                                    .font(.system(size: 12))
                                    .foregroundStyle(connectionSucceeded ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.red))
                                    .lineLimit(1)
                            }
                        }

                        Spacer()

                        GlassEffectContainer(spacing: 8) {
                            HStack(spacing: 8) {
                                Button {
                                    verifyAndFetchModels()
                                } label: {
                                    HStack(spacing: 6) {
                                        if isTesting {
                                            ProgressView().controlSize(.mini)
                                        }
                                        Text(isTesting ? "Verifying…" : "Verify & fetch models")
                                            .font(.system(size: 12.5, weight: .medium))
                                    }
                                }
                                .buttonStyle(.glass)
                                .buttonBorderShape(.capsule)
                                .disabled(isTesting)

                                Button {
                                    saveCredentials()
                                } label: {
                                    Text("Save")
                                        .font(.system(size: 12.5, weight: .medium))
                                }
                                .buttonStyle(.glassProminent)
                                .buttonBorderShape(.capsule)
                            }
                        }
                    }
                    .padding(.top, 12)
                }

                // Models section (virtualized LazyVStack + O(1) Set lookups for 400+ models)
                let models = allKnownModels
                let enabledSet = provider.enabledModelSet
                let starredSet = provider.starredModelSet
                let allEnabled = !models.isEmpty && models.allSatisfy { enabledSet.contains($0) }

                LazyVStack(alignment: .leading, spacing: 0) {
                    SettingsSectionHeader(
                        title: "Models",
                        trailing: AnyView(
                            HStack(spacing: 8) {
                                if models.count > 1 {
                                    SettingsActionPillButton(title: allEnabled ? "Disable all" : "Enable all") {
                                        if allEnabled {
                                            provider.enabledModels = []
                                        } else {
                                            provider.enabledModels = models
                                            if provider.modelIdentifier.isEmpty, let first = models.first {
                                                provider.modelIdentifier = first
                                            }
                                        }
                                        try? modelContext.save()
                                    }
                                }

                                TextField("Add model ID…", text: $customModelDraft)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 12, design: .monospaced))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4.5)
                                    .frame(width: 156)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                                            .fill(Color.primary.opacity(0.055))
                                    )
                                    .onSubmit(addManualModel)

                                SettingsActionPillButton(title: "Add", action: addManualModel)
                            }
                        )
                    )

                    if models.count > 6 || !modelSearch.isEmpty {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                            TextField("Filter \(models.count) models…", text: $modelSearch)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12.5))
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 32)
                        .glassEffect(.clear.interactive(), in: Capsule())
                        .padding(.bottom, 10)
                    }

                    if models.isEmpty {
                        Text("Click \"Verify & fetch models\" or enter a model ID above to expose models in the chat selector.")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 12)
                    } else {
                        ForEach(models, id: \.self) { modelID in
                            let isStarred = starredSet.contains(modelID)
                            let isModelOn = enabledSet.contains(modelID)
                            HStack(spacing: 12) {
                                Button {
                                    withAnimation(.snappy(duration: 0.2)) {
                                        provider.toggleStar(for: modelID)
                                        try? modelContext.save()
                                    }
                                } label: {
                                    Image(systemName: isStarred ? "star.fill" : "star")
                                        .font(.system(size: 12.5))
                                        .symbolRenderingMode(.hierarchical)
                                        .foregroundStyle(isStarred ? Color.orange : Color.secondary.opacity(0.45))
                                }
                                .buttonStyle(.plain)
                                .help("Pin to top of Model Selector")

                                Text(modelID)
                                    .font(.system(size: 13, design: .monospaced))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)

                                Spacer()

                                Toggle("", isOn: Binding(
                                    get: { isModelOn },
                                    set: { newValue in
                                        provider.setModel(modelID, enabled: newValue)
                                        try? modelContext.save()
                                    }
                                ))
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                            }
                            .padding(.vertical, 9)

                            Divider().opacity(0.4)
                        }
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 20)
        }
        .scrollEdgeEffectStyle(.soft, for: .vertical)
        .onAppear {
            apiKey = KeychainService.read(for: provider.keychainAccount) ?? ""
            if provider.baseURL != provider.kind.defaultBaseURL && !provider.baseURL.isEmpty {
                showBaseURLOverride = true
            }
        }
    }

    private func addManualModel() {
        let trimmed = customModelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !provider.discoveredModels.contains(trimmed) {
            provider.discoveredModels = [trimmed] + provider.discoveredModels
        }
        provider.setModel(trimmed, enabled: true)
        customModelDraft = ""
        try? modelContext.save()
    }

    private func saveCredentials() {
        if !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            KeychainService.save(apiKey: apiKey, for: provider.keychainAccount)
        } else if provider.kind == .custom {
            KeychainService.delete(for: provider.keychainAccount)
        }
        if provider.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            provider.baseURL = provider.kind.defaultBaseURL
        }
        provider.createdAt = Date()
        try? modelContext.save()
        connectionSucceeded = true
        connectionMessage = "Saved in Keychain"
    }

    private func verifyAndFetchModels() {
        isTesting = true
        connectionMessage = nil
        let targetBase = provider.baseURL.isEmpty ? provider.kind.defaultBaseURL : provider.baseURL
        let key = apiKey
        let kind = provider.kind
        let hadNoDiscoveredModels = provider.discoveredModels.isEmpty
        let started = Date()

        Task {
            let result = await ProviderClient.testAndFetchModels(kind: kind, baseURL: targetBase, apiKey: key)
            let elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
            isTesting = false
            connectionSucceeded = result.isConnected
            if result.isConnected {
                connectionMessage = "Connected · \(elapsedMs) ms"
                if !result.models.isEmpty {
                    provider.discoveredModels = result.models
                    if hadNoDiscoveredModels || provider.enabledModels.isEmpty {
                        // Enable all discovered models by default on first connection
                        provider.enabledModels = result.models
                        if !result.models.contains(provider.modelIdentifier), let first = result.models.first {
                            provider.modelIdentifier = first
                        }
                    }
                }
                saveCredentials()
            } else {
                connectionMessage = result.message
            }
        }
    }
}

// MARK: - Add Custom Provider Sheet

private struct AddCustomProviderSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onAdd: (CustomProvider) -> Void

    @State private var selectedPresetID: String = CustomProviderPreset.all[0].id
    @State private var name: String = CustomProviderPreset.all[0].name
    @State private var baseURL: String = CustomProviderPreset.all[0].baseURL
    @State private var modelID: String = CustomProviderPreset.all[0].defaultModel
    @State private var apiKey: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("Add provider")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.small)
                .accessibilityLabel("Close")
            }

            Divider().opacity(0.5)

            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("Template")
                        .font(.system(size: 13, weight: .medium))
                    Spacer()
                    Picker("", selection: $selectedPresetID) {
                        ForEach(CustomProviderPreset.all) { preset in
                            Text(preset.name).tag(preset.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 240)
                    .onChange(of: selectedPresetID) { _, newID in
                        guard let preset = CustomProviderPreset.all.first(where: { $0.id == newID }) else { return }
                        name = preset.id == "custom" ? "" : preset.name
                        baseURL = preset.baseURL
                        modelID = preset.defaultModel
                    }
                }

                fieldRow("Name", placeholder: "e.g. Ollama, OpenRouter", text: $name, monospaced: false)
                fieldRow("Base URL", placeholder: "http://localhost:11434/v1", text: $baseURL, monospaced: true)
                fieldRow("Model ID", placeholder: "e.g. llama3.2", text: $modelID, monospaced: true)

                HStack {
                    Text("API Key")
                        .font(.system(size: 13, weight: .medium))
                    Spacer()
                    SecureField("Optional · Keychain", text: $apiKey)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5, design: .monospaced))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(width: 240)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color.primary.opacity(0.055))
                        )
                }
            }

            Spacer()

            HStack {
                Spacer()
                GlassEffectContainer(spacing: 8) {
                    HStack(spacing: 8) {
                        SettingsActionPillButton(title: "Cancel") { dismiss() }

                        Button {
                            let created = CustomProvider(
                                name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                kind: .custom,
                                baseURL: baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
                                modelIdentifier: modelID.trimmingCharacters(in: .whitespacesAndNewlines),
                                isEnabled: true
                            )
                            if !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                KeychainService.save(apiKey: apiKey, for: created.keychainAccount)
                            }
                            onAdd(created)
                            dismiss()
                        } label: {
                            Text("Add provider")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        .buttonStyle(.glassProminent)
                        .buttonBorderShape(.capsule)
                        .disabled(
                            name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                            baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        )
                    }
                }
            }
        }
        .padding(22)
        .frame(width: 450, height: 340)
    }

    private func fieldRow(_ label: String, placeholder: String, text: Binding<String>, monospaced: Bool) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 13, weight: .medium))
            Spacer()
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .font(monospaced ? .system(size: 12.5, design: .monospaced) : .system(size: 13))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(width: 240)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(0.055))
                )
        }
    }
}

// MARK: - General Settings Pane

private struct GeneralSettingsPane: View {
    @AppStorage("defaultNewThreadModelID") private var defaultModelID: String = "apple.on_device"
    @AppStorage(SpotlightIndexService.enabledStorageKey) private var spotlightEnabled: Bool = true
    @AppStorage(GlobalHotKeyService.enabledStorageKey) private var quickAskHotKeyEnabled: Bool = true
    @Query(sort: \CustomProvider.createdAt, order: .forward) private var providers: [CustomProvider]
    @Query(sort: \LocalCoreAIModel.createdAt, order: .reverse) private var coreAIModels: [LocalCoreAIModel]

    @State private var isRebuildingSpotlight: Bool = false
    @State private var spotlightStatusMessage: String? = nil

    private var availableDefaultModels: [SelectableModel] {
        var list = [SelectableModel.builtInAppleModels[0]]
        if AgentRuntime.hasPrivateCloudEntitlement {
            list.append(SelectableModel.builtInAppleModels[1])
        }
        for model in coreAIModels {
            list.append(model.asSelectableModel)
        }
        for provider in providers where provider.isReadyForUse {
            list.append(contentsOf: provider.activeSelectableModels)
        }
        return list
    }

    private var validDefaultModelSelection: Binding<String> {
        let validIDs = Set(availableDefaultModels.map(\.id))
        return Binding(
            get: { validIDs.contains(defaultModelID) ? defaultModelID : "apple.on_device" },
            set: { defaultModelID = $0 }
        )
    }

    private func normalizeDefaultModelIfNeeded() {
        let validIDs = Set(availableDefaultModels.map(\.id))
        if !validIDs.contains(defaultModelID) {
            defaultModelID = "apple.on_device"
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 0) {
                    SettingsSectionHeader(title: "Your setup")

                    // Default model row
                    HStack(alignment: .center, spacing: 16) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Default model")
                                .font(.system(size: 13.5, weight: .medium))
                            Text("Model selected automatically when you start a new conversation.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                        }

                        Spacer(minLength: 16)

                        Picker("", selection: validDefaultModelSelection) {
                            ForEach(availableDefaultModels) { model in
                                Text(model.title).tag(model.id)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 200)
                    }
                    .padding(.vertical, 14)

                    Divider().opacity(0.45)

                    // Direct pass-through status row
                    HStack(alignment: .center, spacing: 16) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text("Direct model pass-through")
                                    .font(.system(size: 13.5, weight: .medium))
                                SettingsInlineBadge(text: "Default")
                            }
                            Text("Messages go straight to the selected model with zero hidden system prompt. Native tools activate automatically when needed.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 14)
                }

                VStack(alignment: .leading, spacing: 0) {
                    SettingsSectionHeader(title: "Quick Ask")

                    HStack(alignment: .center, spacing: 16) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text("Global Quick-Ask panel")
                                    .font(.system(size: 13.5, weight: .medium))
                                SettingsInlineBadge(text: "⌥Space")
                            }
                            Text("Summon a floating Liquid Glass panel from any app or full-screen Space without Accessibility permissions.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                        }

                        Spacer(minLength: 16)

                        Toggle("", isOn: Binding(
                            get: { quickAskHotKeyEnabled },
                            set: { newValue in
                                quickAskHotKeyEnabled = newValue
                                GlobalHotKeyService.shared.setEnabled(newValue)
                            }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                    }
                    .padding(.vertical, 14)
                }

                VStack(alignment: .leading, spacing: 0) {
                    SettingsSectionHeader(title: "Spotlight Search")

                    HStack(alignment: .center, spacing: 16) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text("Index conversations in Spotlight")
                                    .font(.system(size: 13.5, weight: .medium))
                                SettingsInlineBadge(text: "⌘Space")
                            }
                            Text("Find past conversations and jump straight into any thread from macOS Spotlight.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                        }

                        Spacer(minLength: 16)

                        Toggle("", isOn: Binding(
                            get: { spotlightEnabled },
                            set: { newValue in
                                spotlightEnabled = newValue
                                spotlightStatusMessage = nil
                                SpotlightIndexService.shared.setIndexingEnabled(newValue)
                            }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                    }
                    .padding(.vertical, 14)

                    if spotlightEnabled {
                        Divider().opacity(0.45)

                        HStack(alignment: .center, spacing: 16) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Spotlight index")
                                    .font(.system(size: 13.5, weight: .medium))
                                Text(spotlightStatusMessage ?? "Automatically updated locally as you chat.")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.secondary)
                            }

                            Spacer(minLength: 16)

                            if isRebuildingSpotlight {
                                ProgressView()
                                    .controlSize(.mini)
                            } else {
                                SettingsActionPillButton(title: "Rebuild index") {
                                    isRebuildingSpotlight = true
                                    spotlightStatusMessage = nil
                                    Task {
                                        let count = await SpotlightIndexService.shared.rebuildIndex()
                                        isRebuildingSpotlight = false
                                        spotlightStatusMessage = count == 1
                                            ? "Indexed 1 conversation"
                                            : "Indexed \(count) conversations"
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 14)
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 22)
        }
        .scrollEdgeEffectStyle(.soft, for: .vertical)
        .onAppear {
            normalizeDefaultModelIfNeeded()
        }
        .onChange(of: availableDefaultModels.map(\.id)) { _, _ in
            normalizeDefaultModelIfNeeded()
        }
    }
}

// MARK: - Appearance Settings Pane

private struct AppearanceSettingsPane: View {
    @AppStorage("appAppearanceMode") private var appearanceRaw: String = AppAppearanceMode.system.rawValue
    @AppStorage("responseTextScale") private var textScaleRaw: String = ResponseTextScale.standard.rawValue
    @AppStorage("appTypographyStyle") private var typographyRaw: String = AppTypographyStyle.studio.rawValue

    private var appearanceBinding: Binding<AppAppearanceMode> {
        Binding(
            get: { AppAppearanceMode(rawValue: appearanceRaw) ?? .system },
            set: { appearanceRaw = $0.rawValue }
        )
    }

    private var textScaleBinding: Binding<ResponseTextScale> {
        Binding(
            get: { ResponseTextScale(rawValue: textScaleRaw) ?? .standard },
            set: { textScaleRaw = $0.rawValue }
        )
    }

    private var typographyBinding: Binding<AppTypographyStyle> {
        Binding(
            get: { AppTypographyStyle(rawValue: typographyRaw) ?? .studio },
            set: { typographyRaw = $0.rawValue }
        )
    }

    private var activeTypography: AppTypographyStyle {
        AppTypographyStyle(rawValue: typographyRaw) ?? .studio
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 0) {
                    SettingsSectionHeader(title: "Interface")

                    HStack(alignment: .center, spacing: 16) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Theme")
                                .font(.system(size: 13.5, weight: .medium))
                            Text("Match macOS appearance or lock to light or dark mode.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 16)
                        SettingsSegmentedControl(
                            options: AppAppearanceMode.allCases,
                            selection: appearanceBinding,
                            titleFor: \.title
                        )
                    }
                    .padding(.vertical, 14)

                    Divider().opacity(0.45)

                    HStack(alignment: .center, spacing: 16) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Typography")
                                .font(.system(size: 13.5, weight: .medium))
                            Text(activeTypography.description)
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 16)
                        SettingsSegmentedControl(
                            options: AppTypographyStyle.allCases,
                            selection: typographyBinding,
                            titleFor: \.title
                        )
                    }
                    .padding(.vertical, 14)

                    Divider().opacity(0.45)

                    HStack(alignment: .center, spacing: 16) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Response text size")
                                .font(.system(size: 13.5, weight: .medium))
                            Text("Adjusts reading size across conversations.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 16)
                        SettingsSegmentedControl(
                            options: ResponseTextScale.allCases,
                            selection: textScaleBinding,
                            titleFor: \.title
                        )
                    }
                    .padding(.vertical, 14)

                    Divider().opacity(0.45)

                    HStack(alignment: .center, spacing: 16) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Code font")
                                .font(.system(size: 13.5, weight: .medium))
                            Text("Used for inline tokens and fenced Markdown code blocks.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 16)
                        Text("SF Mono")
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 14)
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 22)
        }
        .scrollEdgeEffectStyle(.soft, for: .vertical)
    }
}

// MARK: - Privacy & Data Settings Pane

private struct PrivacySettingsPane: View {
    @Environment(\.modelContext) private var modelContext
    @State private var threadCount: Int = 0
    @State private var confirmClearHistory: Bool = false

    private func refreshThreadCount() {
        threadCount = (try? modelContext.fetchCount(FetchDescriptor<AgentThread>())) ?? 0
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 0) {
                    SettingsSectionHeader(title: "Security & storage")

                    HStack(alignment: .center, spacing: 16) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text("API key storage")
                                    .font(.system(size: 13.5, weight: .medium))
                                SettingsInlineBadge(text: "Local only")
                            }
                            Text("Provider credentials are encrypted in macOS Keychain and never leave this Mac except to authenticate with the selected provider.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 14)

                    Divider().opacity(0.45)

                    HStack(alignment: .center, spacing: 16) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Conversation history")
                                .font(.system(size: 13.5, weight: .medium))
                            Text("\(threadCount) local \(threadCount == 1 ? "conversation" : "conversations") stored on this Mac.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                        }

                        Spacer(minLength: 16)

                        SettingsActionPillButton(title: "Clear all", role: .destructive) {
                            confirmClearHistory = true
                        }
                    }
                    .padding(.vertical, 14)
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 22)
        }
        .scrollEdgeEffectStyle(.soft, for: .vertical)
        .onAppear(perform: refreshThreadCount)
        .alert("Clear all conversations?", isPresented: $confirmClearHistory) {
            Button("Cancel", role: .cancel) {}
            Button("Clear All", role: .destructive) {
                try? modelContext.delete(model: AgentThread.self)
                try? modelContext.save()
                SpotlightIndexService.shared.removeAll()
                refreshThreadCount()
            }
        } message: {
            Text("This permanently deletes all local conversation threads from this Mac. Your saved provider API keys in Keychain will not be affected.")
        }
    }
}

// MARK: - Core AI Settings Pane (macOS 27 On-Device .aimodel / .aimodelc Runtime)

private struct CoreAISettingsPane: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \LocalCoreAIModel.createdAt, order: .reverse) private var coreAIModels: [LocalCoreAIModel]

    @State private var specializingIDs: Set<UUID> = []
    @State private var statusMessage: String? = nil
    @State private var statusIsError: Bool = false
    @State private var isCoreAIImporterPresented: Bool = false

    private var architectureName: String {
        CoreAIRuntimeService.deviceArchitectureName
    }

    private var computeUnits: [String] {
        CoreAIRuntimeService.availableComputeUnitNames
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                // 1. Apple Silicon Hardware Telemetry
                VStack(alignment: .leading, spacing: 0) {
                    SettingsSectionHeader(title: "Apple Silicon Runtime")

                    HStack(alignment: .center, spacing: 16) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text("Device architecture")
                                    .font(.system(size: 13.5, weight: .medium))
                                SettingsInlineBadge(text: architectureName)
                            }
                            Text("Core AI compiles `.aimodel` and `.aimodelc` bundles specifically for this Mac’s silicon.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                        }

                        Spacer(minLength: 16)

                        HStack(spacing: 6) {
                            ForEach(computeUnits, id: \.self) { unit in
                                SettingsInlineBadge(text: unit)
                            }
                        }
                    }
                    .padding(.vertical, 14)
                }

                // 2. Local .aimodel Library
                VStack(alignment: .leading, spacing: 0) {
                    SettingsSectionHeader(
                        title: "On-device models",
                        trailing: AnyView(
                            SettingsActionPillButton(title: "Import .aimodel…") {
                                isCoreAIImporterPresented = true
                            }
                        )
                    )

                    if let statusMessage {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(statusIsError ? Color.red : Color.green)
                                .frame(width: 6, height: 6)
                            Text(statusMessage)
                                .font(.system(size: 12))
                                .foregroundStyle(statusIsError ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
                        }
                        .padding(.bottom, 10)
                    }

                    if coreAIModels.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "memorychip")
                                .font(.system(size: 22))
                                .symbolRenderingMode(.hierarchical)
                                .foregroundStyle(.tertiary)
                            Text("No Core AI models imported")
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(.primary)
                            Text("Import a `.aimodel` or compiled `.aimodelc` bundle to specialize it for Apple Silicon and run it locally.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 380)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 28)
                    } else {
                        ForEach(Array(coreAIModels.enumerated()), id: \.element.id) { index, record in
                            coreAIModelRow(record)
                            if index < coreAIModels.count - 1 {
                                Divider().opacity(0.45)
                            }
                        }
                    }
                }

                // 3. Specialization Cache
                VStack(alignment: .leading, spacing: 0) {
                    SettingsSectionHeader(title: "Specialization cache")

                    HStack(alignment: .center, spacing: 16) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Compiled model cache")
                                .font(.system(size: 13.5, weight: .medium))
                            Text("Clears cached Apple Silicon executables in `AIModelCache.default`. Models will re-specialize on next load.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                        }

                        Spacer(minLength: 16)

                        SettingsActionPillButton(title: "Clear cache", role: .destructive) {
                            do {
                                try CoreAIRuntimeService.clearAllCaches()
                                for record in coreAIModels {
                                    record.specializationBookmarkData = nil
                                    record.isSpecialized = false
                                }
                                try? modelContext.save()
                                statusIsError = false
                                statusMessage = "Cleared Core AI specialization cache"
                            } catch {
                                statusIsError = true
                                statusMessage = error.localizedDescription
                            }
                        }
                    }
                    .padding(.vertical, 14)
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 22)
        }
        .scrollEdgeEffectStyle(.soft, for: .vertical)
        .fileImporter(
            isPresented: $isCoreAIImporterPresented,
            allowedContentTypes: [.package, .folder, .item],
            allowsMultipleSelection: false
        ) { result in
            handleCoreAIImport(result)
        }
    }

    private func coreAIModelRow(_ record: LocalCoreAIModel) -> some View {
        let isBusy = specializingIDs.contains(record.id)
        let functionsText = record.functionNames.isEmpty
            ? record.filePath
            : "Functions: \(record.functionNames.joined(separator: ", "))"

        return HStack(alignment: .center, spacing: 14) {
            Image(systemName: "cpu")
                .font(.system(size: 17, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(record.name.isEmpty ? "Core AI Model" : record.name)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if record.isSpecialized {
                        SettingsInlineBadge(text: "Specialized · \(record.lastSpecializedArchitecture)")
                    } else {
                        SettingsInlineBadge(text: "Unspecialized")
                    }
                }

                Text(functionsText)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 12)

            Picker("", selection: Binding(
                get: { record.computePreference },
                set: { newPref in
                    record.computePreference = newPref
                    record.isSpecialized = false
                    record.specializationBookmarkData = nil
                    try? modelContext.save()
                }
            )) {
                ForEach(CoreAIComputePreference.allCases) { pref in
                    Text(pref.title).tag(pref)
                }
            }
            .labelsHidden()
            .frame(width: 118)

            if isBusy {
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 78)
            } else {
                SettingsActionPillButton(title: record.isSpecialized ? "Re-run" : "Specialize") {
                    specializeModel(record)
                }
            }

            Button(role: .destructive) {
                removeCoreAIModel(record)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Remove model")
        }
        .padding(.vertical, 12)
    }

    private func handleCoreAIImport(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else {
            if case .failure(let error) = result {
                statusIsError = true
                statusMessage = error.localizedDescription
            }
            return
        }

        let didAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didAccess { url.stopAccessingSecurityScopedResource() }
        }

        let ext = url.pathExtension.lowercased()
        guard ext == "aimodel" || ext == "aimodelc" else {
            statusIsError = true
            statusMessage = "Please select a .aimodel or .aimodelc package."
            return
        }

        let bookmark = (try? url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )) ?? Data()

        let inspection = try? CoreAIRuntimeService.inspectAsset(at: url)
        let record = LocalCoreAIModel(
            name: inspection?.displayName ?? url.deletingPathExtension().lastPathComponent,
            filePath: url.path,
            securityBookmarkData: bookmark,
            author: inspection?.author ?? "",
            license: inspection?.license ?? "",
            modelDescription: inspection?.modelDescription ?? "",
            functionNames: inspection?.functionNames ?? [],
            computeTypes: inspection?.computeTypes ?? [],
            storageTypes: inspection?.storageTypes ?? [],
            computePreference: .automatic
        )

        modelContext.insert(record)
        try? modelContext.save()
        statusIsError = false
        statusMessage = "Imported \(record.name)"
    }

    private func specializeModel(_ record: LocalCoreAIModel) {
        specializingIDs.insert(record.id)
        statusMessage = nil

        let secBookmark = record.securityBookmarkData
        let path = record.filePath
        let pref = record.computePreference
        let recordID = record.id

        Task {
            do {
                let result = try await CoreAIRuntimeService.specialize(
                    securityBookmarkData: secBookmark,
                    fallbackPath: path,
                    computePreference: pref
                )
                record.specializationBookmarkData = result.bookmarkData
                record.functionNames = result.functionNames
                record.lastSpecializedArchitecture = result.architectureName
                record.lastSpecializedAt = Date()
                record.isSpecialized = true
                try? modelContext.save()

                statusIsError = false
                statusMessage = "Specialized \(record.name) for \(result.architectureName) in \(result.elapsedMs) ms"
            } catch {
                statusIsError = true
                statusMessage = "Specialization failed: \(error.localizedDescription)"
            }
            specializingIDs.remove(recordID)
        }
    }

    private func removeCoreAIModel(_ record: LocalCoreAIModel) {
        CoreAIRuntimeService.clearCache(
            specializationBookmarkData: record.specializationBookmarkData,
            securityBookmarkData: record.securityBookmarkData,
            fallbackPath: record.filePath
        )
        modelContext.delete(record)
        try? modelContext.save()
        statusIsError = false
        statusMessage = "Removed \(record.name)"
    }
}

// MARK: - MCP Servers Settings Pane (Zero-Dependency Native stdio & Streamable HTTP)

private struct MCPSettingsPane: View {
    @State private var configs: [MCPServerConfig] = []
    @State private var connectedIDs: Set<String> = []
    @State private var errorsByID: [String: String] = [:]
    @State private var toolsByID: [String: [MCPToolDescriptor]] = [:]
    @State private var busyServerIDs: Set<String> = []
    @State private var expandedServerIDs: Set<String> = []
    @State private var showingAddSheet: Bool = false
    @State private var statusBanner: String? = nil
    @State private var statusIsError: Bool = false

    private func reloadState() {
        let reg = NativeMCPRegistry.shared
        let list = reg.savedConfigs()
        configs = list
        connectedIDs = reg.connectedServerIDs()
        errorsByID = reg.serverErrors()
        var map: [String: [MCPToolDescriptor]] = [:]
        for cfg in list {
            map[cfg.id] = reg.tools(forServerID: cfg.id)
        }
        toolsByID = map
    }

    private var totalDiscoveredTools: Int {
        toolsByID.values.reduce(0) { $0 + $1.count }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                VStack(alignment: .leading, spacing: 0) {
                    SettingsSectionHeader(
                        title: "Model Context Protocol",
                        trailing: AnyView(
                            HStack(spacing: 8) {
                                if totalDiscoveredTools > 0 {
                                    SettingsInlineBadge(text: "\(totalDiscoveredTools) live tools")
                                }
                                SettingsActionPillButton(title: "Add MCP Server") {
                                    showingAddSheet = true
                                }
                            }
                        )
                    )

                    Text("Connect local `stdio` or remote `Streamable HTTP` MCP servers. Discovered tools bridge automatically into the agent with zero system-prompt bloat and zero repo files.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .padding(.bottom, 12)

                    if let statusBanner {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(statusIsError ? Color.red : Color.green)
                                .frame(width: 6, height: 6)
                            Text(statusBanner)
                                .font(.system(size: 12))
                                .foregroundStyle(statusIsError ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
                        }
                        .padding(.bottom, 10)
                    }

                    if configs.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "puzzlepiece.extension")
                                .font(.system(size: 22))
                                .symbolRenderingMode(.hierarchical)
                                .foregroundStyle(.tertiary)
                            Text("No MCP servers configured")
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(.primary)
                            Text("Add a local stdio server (e.g. `npx -y @modelcontextprotocol/server-github`) or a Streamable HTTP endpoint.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 400)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 28)
                    } else {
                        ForEach(Array(configs.enumerated()), id: \.element.id) { index, cfg in
                            mcpServerRow(cfg)
                            if index < configs.count - 1 {
                                Divider().opacity(0.45)
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 0) {
                    SettingsSectionHeader(title: "Configuration file")

                    HStack(alignment: .center, spacing: 16) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Application Support storage")
                                .font(.system(size: 13.5, weight: .medium))
                            Text(NativeMCPRegistry.configFileURL.path)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }

                        Spacer(minLength: 16)

                        SettingsActionPillButton(title: "Reveal in Finder") {
                            let url = NativeMCPRegistry.configFileURL
                            let dir = url.deletingLastPathComponent()
                            if !FileManager.default.fileExists(atPath: dir.path) {
                                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                            }
                            if FileManager.default.fileExists(atPath: url.path) {
                                NSWorkspace.shared.activateFileViewerSelecting([url])
                            } else {
                                NSWorkspace.shared.open(dir)
                            }
                        }
                    }
                    .padding(.vertical, 12)
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 22)
        }
        .scrollEdgeEffectStyle(.soft, for: .vertical)
        .onAppear { reloadState() }
        .sheet(isPresented: $showingAddSheet) {
            AddMCPServerSheet { newConfig in
                connectServer(newConfig)
            }
        }
    }

    private func mcpServerRow(_ cfg: MCPServerConfig) -> some View {
        let isConnected = connectedIDs.contains(cfg.id)
        let isBusy = busyServerIDs.contains(cfg.id)
        let errorText = errorsByID[cfg.id]
        let tools = toolsByID[cfg.id] ?? []
        let isExpanded = expandedServerIDs.contains(cfg.id)

        let transportBadge: String
        let transportSummary: String
        switch cfg.transport {
        case .stdio(let cmd, let args, _):
            transportBadge = "stdio"
            transportSummary = ([cmd] + args).joined(separator: " ")
        case .streamableHTTP(let url, _):
            transportBadge = "HTTP"
            transportSummary = url
        }

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                Circle()
                    .fill(isConnected ? Color.green : (errorText != nil ? Color.red : Color.secondary.opacity(0.4)))
                    .frame(width: 7, height: 7)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text(cfg.displayName)
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(.primary)
                        SettingsInlineBadge(text: transportBadge)
                        if isConnected {
                            SettingsInlineBadge(text: tools.count == 1 ? "1 tool" : "\(tools.count) tools")
                        }
                    }

                    Text(transportSummary)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if let errorText, !errorText.isEmpty {
                        Text(errorText)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.red)
                            .lineLimit(2)
                    }
                }

                Spacer(minLength: 10)

                if !tools.isEmpty {
                    Button {
                        withAnimation(.snappy(duration: 0.18)) {
                            if isExpanded { expandedServerIDs.remove(cfg.id) }
                            else { expandedServerIDs.insert(cfg.id) }
                        }
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .frame(width: 22, height: 22)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Show discovered tools")
                }

                if isBusy {
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 76)
                } else {
                    SettingsActionPillButton(title: isConnected ? "Reconnect" : "Connect") {
                        connectServer(cfg)
                    }
                }

                Toggle("", isOn: Binding(
                    get: { cfg.enabled },
                    set: { newValue in
                        toggleServer(cfg, enabled: newValue)
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)

                Button(role: .destructive) {
                    removeServer(cfg)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Remove MCP server")
            }

            if isExpanded && !tools.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(tools, id: \.exposedName) { tool in
                        HStack(alignment: .top, spacing: 8) {
                            Text(tool.exposedName)
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(.primary.opacity(0.88))
                            Text(tool.description)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(.leading, 19)
                .padding(.vertical, 4)
            }
        }
        .padding(.vertical, 12)
    }

    private func connectServer(_ cfg: MCPServerConfig) {
        busyServerIDs.insert(cfg.id)
        statusBanner = nil
        var enabledCfg = cfg
        enabledCfg.enabled = true
        Task {
            let result = await NativeMCPRegistry.shared.connect(config: enabledCfg, persist: true)
            busyServerIDs.remove(cfg.id)
            reloadState()
            switch result {
            case .success(let tools):
                statusIsError = false
                statusBanner = "Connected \(cfg.displayName) (\(tools.count) tools ready)"
            case .failure(let error):
                statusIsError = true
                statusBanner = "\(cfg.displayName): \(error.localizedDescription)"
            }
        }
    }

    private func toggleServer(_ cfg: MCPServerConfig, enabled: Bool) {
        busyServerIDs.insert(cfg.id)
        Task {
            await NativeMCPRegistry.shared.setEnabled(serverID: cfg.id, enabled: enabled)
            busyServerIDs.remove(cfg.id)
            reloadState()
        }
    }

    private func removeServer(_ cfg: MCPServerConfig) {
        busyServerIDs.insert(cfg.id)
        Task {
            await NativeMCPRegistry.shared.disconnect(serverID: cfg.id, removeConfig: true)
            busyServerIDs.remove(cfg.id)
            expandedServerIDs.remove(cfg.id)
            reloadState()
            statusIsError = false
            statusBanner = "Removed \(cfg.displayName)"
        }
    }
}

private struct AddMCPServerSheet: View {
    enum Mode: String, CaseIterable, Identifiable {
        case stdio = "stdio"
        case http = "http"
        var id: String { rawValue }
        var title: String { self == .stdio ? "Local stdio" : "Streamable HTTP" }
    }

    @Environment(\.dismiss) private var dismiss
    let onAdd: (MCPServerConfig) -> Void

    @State private var mode: Mode = .stdio
    @State private var displayName: String = ""
    @State private var command: String = "npx"
    @State private var argsText: String = ""
    @State private var envText: String = ""
    @State private var urlText: String = "http://localhost:3000/mcp"
    @State private var headersText: String = ""

    private var canSubmit: Bool {
        let nameOK = !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        switch mode {
        case .stdio:
            return nameOK && !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .http:
            return nameOK && URL(string: urlText.trimmingCharacters(in: .whitespacesAndNewlines)) != nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Add MCP Server")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.small)
            }

            Divider().opacity(0.5)

            HStack {
                Text("Transport")
                    .font(.system(size: 13, weight: .medium))
                Spacer()
                SettingsSegmentedControl(options: Mode.allCases, selection: $mode, titleFor: \.title)
            }

            mcpFieldRow("Name", placeholder: "e.g. GitHub, Postgres, Linear", text: $displayName, monospaced: false)

            if mode == .stdio {
                mcpFieldRow("Command", placeholder: "npx / uvx / python3 / /path/to/bin", text: $command, monospaced: true)
                mcpFieldRow("Arguments", placeholder: "-y @modelcontextprotocol/server-github", text: $argsText, monospaced: true)
                mcpFieldRow("Env (KEY=VAL)", placeholder: "Optional, comma-separated", text: $envText, monospaced: true)
            } else {
                mcpFieldRow("Endpoint URL", placeholder: "https://mcp.example.com/mcp", text: $urlText, monospaced: true)
                mcpFieldRow("Headers", placeholder: "Authorization=Bearer …, comma-separated", text: $headersText, monospaced: true)
            }

            Spacer()

            HStack {
                Spacer()
                GlassEffectContainer(spacing: 8) {
                    HStack(spacing: 8) {
                        SettingsActionPillButton(title: "Cancel") { dismiss() }

                        Button {
                            submit()
                        } label: {
                            Text("Add & Connect")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        .buttonStyle(.glassProminent)
                        .buttonBorderShape(.capsule)
                        .disabled(!canSubmit)
                    }
                }
            }
        }
        .padding(22)
        .frame(width: 480, height: 360)
    }

    private func mcpFieldRow(_ label: String, placeholder: String, text: Binding<String>, monospaced: Bool) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 13, weight: .medium))
            Spacer()
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .font(monospaced ? .system(size: 12.5, design: .monospaced) : .system(size: 13))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(width: 280)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(0.055))
                )
        }
    }

    private func parseKeyValuePairs(_ raw: String) -> [String: String]? {
        let pairs = raw.split(separator: ",").compactMap { entry -> (String, String)? in
            let parts = entry.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { return nil }
            let k = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let v = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            return k.isEmpty ? nil : (k, v)
        }
        return pairs.isEmpty ? nil : Dictionary(pairs, uniquingKeysWith: { _, new in new })
    }

    private func submit() {
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let slug = name.lowercased()
            .replacingOccurrences(of: " ", with: "-")
            .filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        let serverID = slug.isEmpty ? "mcp-\(UUID().uuidString.prefix(6))" : slug

        let transport: MCPServerConfig.Transport
        switch mode {
        case .stdio:
            let cmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
            let args = argsText.split(whereSeparator: \.isWhitespace).map(String.init)
            transport = .stdio(command: cmd, args: args, env: parseKeyValuePairs(envText))
        case .http:
            let url = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
            transport = .streamableHTTP(url: url, headers: parseKeyValuePairs(headersText))
        }

        let cfg = MCPServerConfig(id: serverID, displayName: name, transport: transport, enabled: true)
        onAdd(cfg)
        dismiss()
    }
}

