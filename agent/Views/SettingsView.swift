//
//  SettingsView.swift
//  agent
//

import AppKit
import Foundation
import SwiftData
import SwiftUI

enum SettingsPaneID: String, CaseIterable, Identifiable {
    case general = "general"
    case appearance = "appearance"
    case providers = "providers"
    case privacy = "privacy"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "General"
        case .appearance: return "Appearance"
        case .providers: return "Providers"
        case .privacy: return "Privacy & Data"
        }
    }

    var systemImage: String {
        switch self {
        case .general: return "slider.horizontal.3"
        case .appearance: return "paintbrush"
        case .providers: return "cpu"
        case .privacy: return "lock.shield"
        }
    }

    var searchKeywords: [String] {
        switch self {
        case .general: return ["general", "default", "model", "thinking", "reasoning", "direct"]
        case .appearance: return ["appearance", "theme", "dark", "light", "font", "text", "size", "code"]
        case .providers: return ["providers", "api", "key", "claude", "anthropic", "gemini", "google", "openai", "gpt", "ollama", "lm studio", "mlx", "openrouter", "groq", "deepseek", "custom", "endpoint", "models"]
        case .privacy: return ["privacy", "data", "keychain", "security", "system prompt", "history", "clear"]
        }
    }
}

/// Centered `860 × 620` modal Settings sheet modeled on macOS 27 HIG & modern flagship AI clients.
struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AgentRuntime.self) private var runtime

    @State private var selectedPane: SettingsPaneID = .providers
    @State private var searchText: String = ""
    @State private var isHoveringClose: Bool = false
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
        VStack(spacing: 0) {
            // Top modal header bar
            HStack {
                Text("Settings")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)

                Spacer()

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: Circle())
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close Settings")
            }
            .padding(.horizontal, 20)
            .frame(height: 50)

            Divider()
                .opacity(0.55)

            // Main two-column split: fixed searchable left rail + flat detail pane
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
                    case .privacy:
                        PrivacySettingsPane()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color(nsColor: .windowBackgroundColor))
            }
        }
        .frame(width: 860, height: 620)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            if let initial = SettingsPaneID(rawValue: runtime.settingsSelectedTab) {
                selectedPane = initial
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
            .glassEffect(.regular.interactive(), in: Capsule())
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 10)

            // Navigation items
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 2) {
                    let group1 = matchingPanes.filter { $0 == .general || $0 == .appearance }
                    let group2 = matchingPanes.filter { $0 == .providers }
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
                NSWorkspace.shared.open(url)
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
                .foregroundStyle(role == .destructive ? Color.red : Color.primary)
                .padding(.horizontal, 13)
                .padding(.vertical, 6)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Capsule())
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

// MARK: - Providers Settings Pane (Flat Rows + Progressive Disclosure Drill-In)

private enum ProviderRoute: Hashable {
    case cloud(ProviderKind)
    case custom(UUID)
}

private struct ProvidersSettingsPane: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \CustomProvider.createdAt, order: .forward) private var providers: [CustomProvider]

    @State private var activeRoute: ProviderRoute?
    @State private var showingAddCustomSheet: Bool = false

    private var customOnlyProviders: [CustomProvider] {
        providers.filter { $0.kind == .custom }
    }

    var body: some View {
        if let route = activeRoute {
            switch route {
            case .cloud(let kind):
                if let target = providers.first(where: { $0.kind == kind }) {
                    ProviderDetailPane(
                        provider: target,
                        onBack: { activeRoute = nil },
                        onDelete: nil
                    )
                } else {
                    Color.clear.onAppear { activeRoute = nil }
                }
            case .custom(let id):
                if let target = providers.first(where: { $0.id == id }) {
                    ProviderDetailPane(
                        provider: target,
                        onBack: { activeRoute = nil },
                        onDelete: {
                            KeychainService.delete(for: target.keychainAccount)
                            modelContext.delete(target)
                            try? modelContext.save()
                            activeRoute = nil
                        }
                    )
                } else {
                    Color.clear.onAppear { activeRoute = nil }
                }
            }
        } else {
            providersOverview
        }
    }

    private var providersOverview: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                // Section 1: Cloud Providers (Anthropic, Google, OpenAI)
                VStack(alignment: .leading, spacing: 0) {
                    SettingsSectionHeader(title: "Cloud providers")

                    ForEach(Array(ProviderKind.configurableCloudKinds.enumerated()), id: \.element.id) { index, kind in
                        let existing = providers.first(where: { $0.kind == kind })
                        CloudProviderFlatRow(
                            kind: kind,
                            provider: existing,
                            onConfigure: {
                                _ = ensureCloudProvider(kind: kind)
                                activeRoute = .cloud(kind)
                            },
                            onToggleEnabled: { newValue in
                                if let existing {
                                    existing.isEnabled = newValue
                                    try? modelContext.save()
                                }
                            }
                        )

                        if index < ProviderKind.configurableCloudKinds.count - 1 {
                            Divider().opacity(0.45)
                        }
                    }
                }

                // Section 2: Local & Custom Endpoints
                VStack(alignment: .leading, spacing: 0) {
                    SettingsSectionHeader(
                        title: "Local & custom endpoints",
                        trailing: AnyView(
                            SettingsActionPillButton(title: "Add provider") {
                                showingAddCustomSheet = true
                            }
                        )
                    )

                    if customOnlyProviders.isEmpty {
                        HStack(alignment: .center, spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("No custom endpoints connected")
                                    .font(.system(size: 13.5, weight: .medium))
                                    .foregroundStyle(.primary)
                                Text("Connect Ollama, LM Studio, MLX Server, OpenRouter, or any OpenAI-compatible API.")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 14)
                    } else {
                        ForEach(Array(customOnlyProviders.enumerated()), id: \.element.id) { index, provider in
                            CustomEndpointFlatRow(
                                provider: provider,
                                onManage: {
                                    activeRoute = .custom(provider.id)
                                },
                                onToggleEnabled: { newValue in
                                    provider.isEnabled = newValue
                                    try? modelContext.save()
                                }
                            )

                            if index < customOnlyProviders.count - 1 {
                                Divider().opacity(0.45)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 22)
        }
        .scrollEdgeEffectStyle(.soft, for: .vertical)
        .sheet(isPresented: $showingAddCustomSheet) {
            AddCustomProviderSheet { created in
                modelContext.insert(created)
                try? modelContext.save()
                activeRoute = .custom(created.id)
            }
        }
    }

    private func ensureCloudProvider(kind: ProviderKind) -> CustomProvider {
        if let existing = providers.first(where: { $0.kind == kind }) {
            return existing
        }
        let created = CustomProvider(
            name: kind.displayName,
            kind: kind,
            baseURL: kind.defaultBaseURL,
            modelIdentifier: kind.defaultModelID,
            isEnabled: true
        )
        modelContext.insert(created)
        try? modelContext.save()
        return created
    }
}

private struct CloudProviderFlatRow: View {
    let kind: ProviderKind
    let provider: CustomProvider?
    let onConfigure: () -> Void
    let onToggleEnabled: (Bool) -> Void

    private var hasKey: Bool {
        provider?.hasStoredAPIKey ?? false
    }

    private var activeModelsCount: Int {
        provider?.effectiveActiveModelIDs.count ?? 0
    }

    private var subtitleText: String {
        if hasKey, let provider {
            let models = provider.effectiveActiveModelIDs
            if models.isEmpty {
                return "Connected · No models enabled"
            }
            let preview = models.prefix(2).joined(separator: ", ")
            return models.count > 2 ? "\(preview) +\(models.count - 2) more" : preview
        }
        return kind.vendorSubtitle
    }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            ProviderLogoView(kind: kind, size: 19)
                .frame(width: 24, height: 24)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(kind.displayName)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.primary)

                    if hasKey {
                        SettingsInlineBadge(text: activeModelsCount == 1 ? "1 model" : "\(activeModelsCount) models")
                    }
                }

                Text(subtitleText)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 16)

            if hasKey, let provider {
                SettingsActionPillButton(title: "Manage", action: onConfigure)

                Toggle("", isOn: Binding(
                    get: { provider.isEnabled },
                    set: { onToggleEnabled($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            } else {
                SettingsActionPillButton(title: "Connect", action: onConfigure)
            }
        }
        .padding(.vertical, 14)
    }
}

private struct CustomEndpointFlatRow: View {
    let provider: CustomProvider
    let onManage: () -> Void
    let onToggleEnabled: (Bool) -> Void

    private var subtitleText: String {
        let models = provider.effectiveActiveModelIDs
        if models.isEmpty {
            return provider.baseURL
        }
        return "\(models.prefix(2).joined(separator: ", ")) · \(provider.baseURL)"
    }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            ProviderLogoView(kind: .custom, size: 18)
                .frame(width: 24, height: 24)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(provider.name.isEmpty ? "Custom Endpoint" : provider.name)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.primary)

                    if provider.isLocalEndpoint {
                        SettingsInlineBadge(text: "Local only")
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
        .padding(.vertical, 14)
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
        var combined: [String] = []
        for id in provider.enabledModels where !combined.contains(id) {
            combined.append(id)
        }
        if !provider.modelIdentifier.isEmpty, !combined.contains(provider.modelIdentifier) {
            combined.append(provider.modelIdentifier)
        }
        for id in provider.discoveredModels where !combined.contains(id) {
            combined.append(id)
        }
        let query = modelSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return combined }
        return combined.filter { $0.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                // Back breadcrumb + header
                VStack(alignment: .leading, spacing: 14) {
                    Button(action: onBack) {
                        HStack(spacing: 5) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 11, weight: .semibold))
                            Text("Providers")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: Capsule())

                    HStack(spacing: 12) {
                        ProviderLogoView(kind: provider.kind, size: 22)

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
                                revealKey.toggle()
                            } label: {
                                Image(systemName: revealKey ? "eye.slash" : "eye")
                                    .font(.system(size: 12))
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
                            .padding(.horizontal, 13)
                            .padding(.vertical, 6)
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: Capsule())
                        .disabled(isTesting)

                        Button {
                            saveCredentials()
                        } label: {
                            Text("Save")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 15)
                                .padding(.vertical, 6)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.tint(.accentColor).interactive(), in: Capsule())
                    }
                    .padding(.top, 12)
                }

                // Models section (per-model toggles + star pinning)
                VStack(alignment: .leading, spacing: 0) {
                    SettingsSectionHeader(
                        title: "Models",
                        trailing: AnyView(
                            HStack(spacing: 8) {
                                TextField("Add model ID…", text: $customModelDraft)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 12, design: .monospaced))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4.5)
                                    .frame(width: 170)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                                            .fill(Color.primary.opacity(0.055))
                                    )
                                    .onSubmit(addManualModel)

                                SettingsActionPillButton(title: "Add", action: addManualModel)
                            }
                        )
                    )

                    if allKnownModels.count > 6 {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                            TextField("Filter \(provider.discoveredModels.count) models…", text: $modelSearch)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12.5))
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 32)
                        .glassEffect(.regular.interactive(), in: Capsule())
                        .padding(.bottom, 10)
                    }

                    if allKnownModels.isEmpty {
                        Text("Click \"Verify & fetch models\" or enter a model ID above to expose models in the chat selector.")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 12)
                    } else {
                        ForEach(Array(allKnownModels.enumerated()), id: \.element) { index, modelID in
                            HStack(spacing: 12) {
                                Button {
                                    provider.toggleStar(for: modelID)
                                    try? modelContext.save()
                                } label: {
                                    Image(systemName: provider.isModelStarred(modelID) ? "star.fill" : "star")
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(provider.isModelStarred(modelID) ? Color.orange : Color.secondary.opacity(0.45))
                                }
                                .buttonStyle(.plain)
                                .help("Pin to top of Model Selector")

                                Text(modelID)
                                    .font(.system(size: 13, design: .monospaced))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)

                                Spacer()

                                Toggle("", isOn: Binding(
                                    get: { provider.isModelEnabled(modelID) },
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

                            if index < allKnownModels.count - 1 {
                                Divider().opacity(0.4)
                            }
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
                    if provider.enabledModels.isEmpty, let first = result.models.first {
                        provider.setModel(first, enabled: true)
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
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: Circle())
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
                        .foregroundStyle(.white)
                        .padding(.horizontal, 15)
                        .padding(.vertical, 6)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.tint(.accentColor).interactive(), in: Capsule())
                .disabled(
                    name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                    baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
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
    @Query(sort: \CustomProvider.createdAt, order: .forward) private var providers: [CustomProvider]

    private var availableDefaultModels: [SelectableModel] {
        var list = [SelectableModel.builtInAppleModels[0]]
        if AgentRuntime.hasPrivateCloudEntitlement {
            list.append(SelectableModel.builtInAppleModels[1])
        }
        for provider in providers where provider.isReadyForUse {
            list.append(contentsOf: provider.activeSelectableModels)
        }
        return list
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

                        Picker("", selection: $defaultModelID) {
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
                                SettingsInlineBadge(text: "Always on")
                            }
                            Text("Messages go straight to the selected model with zero system prompt or injected tools.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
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
    @Query private var threads: [AgentThread]
    @State private var confirmClearHistory: Bool = false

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
                            Text("\(threads.count) local \(threads.count == 1 ? "conversation" : "conversations") stored on this Mac.")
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
        .alert("Clear all conversations?", isPresented: $confirmClearHistory) {
            Button("Cancel", role: .cancel) {}
            Button("Clear All", role: .destructive) {
                for thread in threads {
                    modelContext.delete(thread)
                }
                try? modelContext.save()
            }
        } message: {
            Text("This permanently deletes all local conversation threads from this Mac. Your saved provider API keys in Keychain will not be affected.")
        }
    }
}
