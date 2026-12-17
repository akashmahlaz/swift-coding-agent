//
//  ModelSelectorPopover.swift
//  agent
//

import Foundation
import SwiftData
import SwiftUI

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
    @Query(sort: \CustomProvider.createdAt, order: .forward) private var customProviders: [CustomProvider]

    @State private var isPopoverPresented: Bool = false
    @State private var isHoveringTrigger: Bool = false

    private var allSelectableModels: [SelectableModel] {
        var list = [SelectableModel.builtInAppleModels[0]]
        if AgentRuntime.hasPrivateCloudEntitlement {
            list.append(SelectableModel.builtInAppleModels[1])
        }
        for provider in customProviders where provider.isReadyForUse {
            list.append(contentsOf: provider.activeSelectableModels)
        }
        return list
    }

    private var activeModel: SelectableModel {
        allSelectableModels.first(where: { $0.id == selectedModelID }) ?? SelectableModel.builtInAppleModels[0]
    }

    private var groups: [ModelSelectorGroup] {
        var result: [ModelSelectorGroup] = []

        let readyProviders = customProviders.filter(\.isReadyForUse)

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

        // 2. Built-in Apple Foundation Models
        var appleModels = [SelectableModel.builtInAppleModels[0]]
        if AgentRuntime.hasPrivateCloudEntitlement {
            appleModels.append(SelectableModel.builtInAppleModels[1])
        }
        result.append(ModelSelectorGroup(
            id: "apple",
            title: "Apple",
            providerKind: .appleOnDevice,
            logoAssetName: nil,
            fallbackSymbol: "apple.logo",
            models: appleModels
        ))

        // 3. One clean group per connected provider (scales cleanly to 10+ providers & 30+ models)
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
                groups: groups,
                selectedModelID: selectedModelID,
                onSelect: { model in
                    selectedModelID = model.id
                    isPopoverPresented = false
                },
                onOpenProvidersSettings: {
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
    let groups: [ModelSelectorGroup]
    let selectedModelID: String
    let onSelect: (SelectableModel) -> Void
    let onOpenProvidersSettings: () -> Void

    @State private var searchText: String = ""
    @State private var hoveredID: String?

    private var filteredGroups: [ModelSelectorGroup] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return groups }
        return groups.compactMap { group in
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
            // Native macOS 27 Liquid Glass Capsule search bar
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

            // Scrollable provider-grouped model list
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if filteredGroups.isEmpty {
                        VStack(spacing: 6) {
                            Image(systemName: "sparkle.magnifyingglass")
                                .font(.system(size: 18, weight: .regular))
                                .foregroundStyle(.tertiary)
                            Text("No matching models")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 24)
                    } else {
                        ForEach(filteredGroups) { group in
                            VStack(alignment: .leading, spacing: 3) {
                                // Clean section header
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
                                .padding(.top, 2)
                                .padding(.bottom, 2)

                                ForEach(group.models) { model in
                                    modelRow(model, groupID: group.id)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
            .scrollEdgeEffectStyle(.soft, for: .vertical)
            .frame(maxHeight: 340)

            Divider().opacity(0.4)

            // Single clean footer action to manage providers
            Button(action: onOpenProvidersSettings) {
                HStack(spacing: 9) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 18)

                    Text("Manage providers…")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)

                    Spacer()

                    Image(systemName: "chevron.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(hoveredID == "manage-providers" ? Color.primary.opacity(0.06) : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { hoveredID = $0 ? "manage-providers" : (hoveredID == "manage-providers" ? nil : hoveredID) }
            .padding(6)
        }
        .frame(width: 324)
    }

    private func modelRow(_ model: SelectableModel, groupID: String) -> some View {
        let rowKey = "\(groupID)::\(model.id)"
        let isSelected = model.id == selectedModelID

        return Button {
            onSelect(model)
        } label: {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.title)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if groupID == "favorites" || model.providerKind.isBuiltInApple {
                        Text(model.subtitle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                if let badge = model.tierBadge, !isSelected {
                    Text(badge)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                }

                if isSelected {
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
                        isSelected
                            ? Color.primary.opacity(0.07)
                            : (hoveredID == rowKey ? Color.primary.opacity(0.05) : Color.clear)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredID = hovering ? rowKey : (hoveredID == rowKey ? nil : hoveredID)
        }
    }
}
