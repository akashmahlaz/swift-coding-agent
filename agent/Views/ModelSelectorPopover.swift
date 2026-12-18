//
//  ModelSelectorPopover.swift
//  agent
//

import Foundation
import SwiftData
import SwiftUI

private enum ProviderChipFilter: Hashable, Identifiable {
    case all
    case apple
    case coreAI
    case provider(UUID)

    var id: String {
        switch self {
        case .all: return "all"
        case .apple: return "apple"
        case .coreAI: return "coreai"
        case .provider(let uuid): return "provider.\(uuid.uuidString)"
        }
    }
}

private struct ProviderChipItem: Identifiable {
    let filter: ProviderChipFilter
    let title: String
    let providerKind: ProviderKind?
    let logoAssetName: String?
    let fallbackSymbol: String

    var id: String { filter.id }
}

private struct ModelSelectorGroup: Identifiable {
    let id: String
    let title: String
    let providerKind: ProviderKind?
    let logoAssetName: String?
    let fallbackSymbol: String
    let models: [SelectableModel]
}

struct ModelSelectorButton: View {
    @Binding var selectedModelID: String
    @Environment(AgentRuntime.self) private var runtime
    @Query(sort: \CustomProvider.createdAt, order: .reverse) private var customProviders: [CustomProvider]
    @Query(sort: \LocalCoreAIModel.createdAt, order: .reverse) private var coreAIModels: [LocalCoreAIModel]

    @State private var isPopoverPresented: Bool = false
    @State private var isHoveringTrigger: Bool = false

    private var readyProviders: [CustomProvider] {
        customProviders.filter(\.isReadyForUse)
    }

    private var activeModel: SelectableModel {
        if let builtIn = SelectableModel.builtInAppleModels.first(where: { $0.id == selectedModelID }) {
            return builtIn
        }
        if selectedModelID.hasPrefix("coreai."),
           let coreAI = coreAIModels.first(where: { "coreai.\($0.id.uuidString)" == selectedModelID }) {
            return coreAI.asSelectableModel
        }
        if selectedModelID.hasPrefix("custom.") {
            for provider in readyProviders {
                if let matched = provider.selectableModel(forCompositeID: selectedModelID) {
                    return matched
                }
            }
        }
        return SelectableModel.builtInAppleModels[0]
    }

    private var providerChips: [ProviderChipItem] {
        var chips: [ProviderChipItem] = [
            ProviderChipItem(
                filter: .all,
                title: "All",
                providerKind: nil,
                logoAssetName: nil,
                fallbackSymbol: "square.grid.2x2"
            ),
            ProviderChipItem(
                filter: .apple,
                title: "Apple",
                providerKind: .appleOnDevice,
                logoAssetName: nil,
                fallbackSymbol: "apple.logo"
            )
        ]

        if !coreAIModels.isEmpty {
            chips.append(
                ProviderChipItem(
                    filter: .coreAI,
                    title: "Core AI",
                    providerKind: .coreAI,
                    logoAssetName: nil,
                    fallbackSymbol: "cpu"
                )
            )
        }

        for provider in readyProviders {
            guard !provider.activeSelectableModels.isEmpty else { continue }
            chips.append(
                ProviderChipItem(
                    filter: .provider(provider.id),
                    title: provider.name.isEmpty ? provider.kind.displayName : provider.name,
                    providerKind: provider.kind,
                    logoAssetName: provider.resolvedLogoAssetName,
                    fallbackSymbol: provider.isLocalEndpoint ? "desktopcomputer" : "cpu"
                )
            )
        }

        return chips
    }

    private var allGroups: [ModelSelectorGroup] {
        var result: [ModelSelectorGroup] = []

        // 1. Starred favorites across all providers (if any)
        let starred = readyProviders
            .flatMap(\.activeSelectableModels)
            .filter(\.isStarred)
        if !starred.isEmpty {
            result.append(ModelSelectorGroup(
                id: "favorites",
                title: "Favorites",
                providerKind: nil,
                logoAssetName: nil,
                fallbackSymbol: "star.fill",
                models: starred
            ))
        }

        // 2. Built-in Apple Foundation Models (On-Device + Private Cloud with lock state)
        result.append(ModelSelectorGroup(
            id: "apple",
            title: "Apple",
            providerKind: .appleOnDevice,
            logoAssetName: nil,
            fallbackSymbol: "apple.logo",
            models: SelectableModel.builtInAppleModels
        ))

        // 3. Imported Core AI (.aimodel / .aimodelc) local models
        if !coreAIModels.isEmpty {
            result.append(ModelSelectorGroup(
                id: "coreai",
                title: "Core AI",
                providerKind: .coreAI,
                logoAssetName: nil,
                fallbackSymbol: "cpu",
                models: coreAIModels.map(\.asSelectableModel)
            ))
        }

        // 4. Connected providers (most recently configured first)
        for provider in readyProviders {
            let models = provider.activeSelectableModels
            guard !models.isEmpty else { continue }
            result.append(ModelSelectorGroup(
                id: "provider.\(provider.id.uuidString)",
                title: provider.name.isEmpty ? provider.kind.displayName : provider.name,
                providerKind: provider.kind,
                logoAssetName: provider.resolvedLogoAssetName,
                fallbackSymbol: provider.isLocalEndpoint ? "desktopcomputer" : "cpu",
                models: models
            ))
        }

        return result
    }

    var body: some View {
        Button {
            isPopoverPresented.toggle()
        } label: {
            HStack(spacing: 6) {
                ProviderLogoView(
                    kind: activeModel.providerKind,
                    logoAssetName: activeModel.logoAssetName,
                    fallbackSymbol: activeModel.fallbackSymbol,
                    size: 13.5
                )

                Text(activeModel.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.9))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                Capsule()
                    .fill(isHoveringTrigger || isPopoverPresented ? Color.primary.opacity(0.07) : Color.clear)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHoveringTrigger = $0 }
        .popover(isPresented: $isPopoverPresented, arrowEdge: .bottom) {
            ModelSelectorPopoverContent(
                chips: providerChips,
                groups: allGroups,
                selectedModelID: selectedModelID,
                onSelect: { model in
                    guard model.isConfigured else { return }
                    selectedModelID = model.id
                    isPopoverPresented = false
                },
                onAddProvider: {
                    isPopoverPresented = false
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(60))
                        runtime.openSettings(tab: "providers")
                    }
                }
            )
        }
        .accessibilityLabel("Select AI model")
    }
}

private struct ModelSelectorPopoverContent: View {
    let chips: [ProviderChipItem]
    let groups: [ModelSelectorGroup]
    let selectedModelID: String
    let onSelect: (SelectableModel) -> Void
    let onAddProvider: () -> Void

    @State private var selectedFilter: ProviderChipFilter = .all
    @State private var searchText: String = ""
    @State private var hoveredID: String?
    @State private var isHoveringAdd: Bool = false
    @Namespace private var chipNamespace

    private var visibleGroups: [ModelSelectorGroup] {
        let scoped: [ModelSelectorGroup]
        switch selectedFilter {
        case .all:
            scoped = groups
        case .apple:
            scoped = groups.filter { $0.id == "apple" }
        case .coreAI:
            scoped = groups.filter { $0.id == "coreai" }
        case .provider(let uuid):
            scoped = groups.filter { $0.id == "provider.\(uuid.uuidString)" }
        }

        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return scoped }

        return scoped.compactMap { group in
            let matchesGroup = group.title.localizedCaseInsensitiveContains(query)
            let filtered = matchesGroup
                ? group.models
                : group.models.filter {
                    $0.title.localizedCaseInsensitiveContains(query) ||
                    $0.subtitle.localizedCaseInsensitiveContains(query)
                }
            guard !filtered.isEmpty else { return nil }
            return ModelSelectorGroup(
                id: group.id,
                title: group.title,
                providerKind: group.providerKind,
                logoAssetName: group.logoAssetName,
                fallbackSymbol: group.fallbackSymbol,
                models: filtered
            )
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 1. Native macOS 27 Liquid Glass Capsule search bar
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)

                TextField("Search models", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, weight: .regular))

                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 13)
            .frame(height: 36)
            .glassEffect(.regular.interactive(), in: Capsule())
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 10)

            // 2. Horizontal connected provider chips + pinned right-side "+" add provider button
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(chips) { chip in
                            providerChipButton(chip)
                        }
                    }
                    .padding(.vertical, 2)
                }

                Divider()
                    .frame(height: 16)
                    .opacity(0.45)

                Button(action: onAddProvider) {
                    Image(systemName: "plus")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(isHoveringAdd ? .primary : .secondary)
                        .frame(width: 26, height: 26)
                        .background(
                            Circle()
                                .fill(isHoveringAdd ? Color.primary.opacity(0.09) : Color.primary.opacity(0.045))
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .onHover { isHoveringAdd = $0 }
                .help("Add or manage providers in Settings")
                .accessibilityLabel("Add provider")
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)

            Divider().opacity(0.4)

            // 3. Scrollable model list filtered by selected horizontal provider chip
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if visibleGroups.isEmpty {
                        VStack(spacing: 6) {
                            Image(systemName: "sparkle.magnifyingglass")
                                .font(.system(size: 18, weight: .regular))
                                .foregroundStyle(.tertiary)
                            Text("No matching models")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 28)
                    } else {
                        ForEach(visibleGroups) { group in
                            Section {
                                ForEach(group.models) { model in
                                    modelRow(model, groupID: group.id)
                                }
                            } header: {
                                // Show section headers when viewing "All" (skip redundant header when filtered to 1 provider)
                                if selectedFilter == .all {
                                    HStack(spacing: 6) {
                                        if let kind = group.providerKind {
                                            ProviderLogoView(
                                                kind: kind,
                                                logoAssetName: group.logoAssetName,
                                                fallbackSymbol: group.fallbackSymbol,
                                                size: 11.5
                                            )
                                        } else {
                                            Image(systemName: "star.fill")
                                                .font(.system(size: 10))
                                                .symbolRenderingMode(.hierarchical)
                                                .foregroundStyle(.orange)
                                        }

                                        Text(group.title)
                                            .font(.system(size: 11.5, weight: .semibold))
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.top, 8)
                                    .padding(.bottom, 2)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
            }
            .scrollEdgeEffectStyle(.soft, for: .vertical)
            .frame(maxHeight: 340)
        }
        .frame(width: 346)
    }

    private func providerChipButton(_ chip: ProviderChipItem) -> some View {
        let isSelected = selectedFilter == chip.filter
        return Button {
            withAnimation(.spring(response: 0.26, dampingFraction: 0.84)) {
                selectedFilter = chip.filter
            }
        } label: {
            HStack(spacing: 5) {
                if let kind = chip.providerKind {
                    ProviderLogoView(
                        kind: kind,
                        logoAssetName: chip.logoAssetName,
                        fallbackSymbol: chip.fallbackSymbol,
                        size: 11.5
                    )
                }

                Text(chip.title)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background {
                if isSelected {
                    Capsule()
                        .fill(Color.primary.opacity(0.11))
                        .matchedGeometryEffect(id: "active-provider-chip", in: chipNamespace)
                } else {
                    Capsule()
                        .fill(Color.primary.opacity(0.045))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func modelRow(_ model: SelectableModel, groupID: String) -> some View {
        let rowKey = "\(groupID)::\(model.id)"
        let isSelected = model.id == selectedModelID
        let isLocked = !model.isConfigured

        return Button {
            if !isLocked {
                onSelect(model)
            }
        } label: {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.title)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(isLocked ? .secondary : .primary)
                        .lineLimit(1)

                    if groupID == "favorites" || model.providerKind.isBuiltInApple {
                        Text(model.subtitle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(isLocked ? .tertiary : .secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                if isLocked {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 11.5, weight: .medium))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.secondary)
                } else if let badge = model.tierBadge, !isSelected {
                    Text(badge)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                }

                if isSelected && !isLocked {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 15, weight: .medium))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(Color.accentColor)
                        .transition(.scale(scale: 0.85).combined(with: .opacity))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        isSelected && !isLocked
                            ? Color.primary.opacity(0.07)
                            : (!isLocked && hoveredID == rowKey ? Color.primary.opacity(0.05) : Color.clear)
                    )
            )
            .opacity(isLocked ? 0.72 : 1.0)
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isLocked)
        .help(isLocked ? "Requires Apple Private Cloud Compute entitlement" : model.title)
        .onHover { hovering in
            hoveredID = hovering ? rowKey : (hoveredID == rowKey ? nil : hoveredID)
        }
    }
}
