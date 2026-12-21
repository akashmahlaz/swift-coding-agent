//
//  ProviderModels.swift
//  agent
//

import CoreGraphics
import Foundation
import FoundationModels
import SwiftData

nonisolated enum ThinkingLevel: String, CaseIterable, Identifiable, Codable, Sendable {
    case light = "light"
    case moderate = "moderate"
    case deep = "deep"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .light: return "Light"
        case .moderate: return "Moderate"
        case .deep: return "Deep"
        }
    }

    var subtitle: String {
        switch self {
        case .light: return "Fastest responses"
        case .moderate: return "Balanced reasoning"
        case .deep: return "Maximum depth for complex tasks"
        }
    }

    var foundationModelsLevel: ContextOptions.ReasoningLevel {
        switch self {
        case .light: return .light
        case .moderate: return .moderate
        case .deep: return .deep
        }
    }
}

nonisolated enum AppAppearanceMode: String, CaseIterable, Identifiable, Sendable {
    case system = "system"
    case light = "light"
    case dark = "dark"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }
}

nonisolated enum ResponseTextScale: String, CaseIterable, Identifiable, Sendable {
    case compact = "compact"
    case standard = "default"
    case comfortable = "large"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .compact: return "Compact"
        case .standard: return "Default"
        case .comfortable: return "Large"
        }
    }

    var bodyFontSize: CGFloat {
        switch self {
        case .compact: return 14.0
        case .standard: return 15.5
        case .comfortable: return 17.0
        }
    }
}

nonisolated enum AppTypographyStyle: String, CaseIterable, Identifiable, Sendable {
    case studio = "studio"
    case editorial = "editorial"
    case rounded = "rounded"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .studio: return "Studio"
        case .editorial: return "Editorial"
        case .rounded: return "Rounded"
        }
    }

    var description: String {
        switch self {
        case .studio: return "SF Pro with tight optical tracking & crisp SF Mono"
        case .editorial: return "Apple New York serif paired with SF Mono"
        case .rounded: return "SF Pro Rounded headings with SF Pro reading body"
        }
    }
}

nonisolated enum ProviderKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case appleOnDevice = "apple_on_device"
    case applePrivateCloud = "apple_private_cloud"
    case coreAI = "core_ai"
    case anthropic = "anthropic"
    case googleGemini = "google_gemini"
    case openAI = "openai"
    case custom = "custom"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .appleOnDevice: return "On-Device"
        case .applePrivateCloud: return "Private Cloud"
        case .coreAI: return "Core AI"
        case .anthropic: return "Claude"
        case .googleGemini: return "Gemini"
        case .openAI: return "OpenAI"
        case .custom: return "Custom Provider"
        }
    }

    var vendorSubtitle: String {
        switch self {
        case .appleOnDevice: return "Apple Foundation Model · 8K context"
        case .applePrivateCloud: return "Apple Private Cloud Compute · 32K context"
        case .coreAI: return "Apple Silicon Core AI · Local .aimodel"
        case .anthropic: return "Anthropic Messages API"
        case .googleGemini: return "Google Gemini API"
        case .openAI: return "OpenAI Chat Completions API"
        case .custom: return "OpenAI-compatible endpoint"
        }
    }

    var privacyLabel: String {
        switch self {
        case .appleOnDevice, .coreAI: return "On-Device"
        case .applePrivateCloud: return "Apple Private Cloud"
        case .anthropic, .googleGemini, .openAI: return "External Cloud API"
        case .custom: return "Custom Endpoint"
        }
    }

    var isBuiltInApple: Bool {
        self == .appleOnDevice || self == .applePrivateCloud
    }

    var requiresAPIKey: Bool {
        switch self {
        case .anthropic, .googleGemini, .openAI:
            return true
        case .appleOnDevice, .applePrivateCloud, .coreAI, .custom:
            return false
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .appleOnDevice, .applePrivateCloud, .coreAI: return ""
        case .anthropic: return "https://api.anthropic.com/v1"
        case .googleGemini: return "https://generativelanguage.googleapis.com/v1beta"
        case .openAI: return "https://api.openai.com/v1"
        case .custom: return "http://localhost:11434/v1"
        }
    }

    var defaultModelID: String {
        switch self {
        case .appleOnDevice: return "apple.on_device"
        case .applePrivateCloud: return "apple.private_cloud"
        case .coreAI: return "coreai.local"
        case .anthropic: return "claude-sonnet-4-5"
        case .googleGemini: return "gemini-2.5-pro"
        case .openAI: return "gpt-4.1"
        case .custom: return "llama3.2"
        }
    }

    static var configurableCloudKinds: [ProviderKind] {
        [.anthropic, .googleGemini, .openAI]
    }
}

struct CustomProviderPreset: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let baseURL: String
    let defaultModel: String
    let subtitle: String
    let isLocal: Bool

    static let all: [CustomProviderPreset] = [
        CustomProviderPreset(
            id: "ollama",
            name: "Ollama",
            baseURL: "http://localhost:11434/v1",
            defaultModel: "llama3.2",
            subtitle: "Local Mac models",
            isLocal: true
        ),
        CustomProviderPreset(
            id: "lmstudio",
            name: "LM Studio",
            baseURL: "http://localhost:1234/v1",
            defaultModel: "local-model",
            subtitle: "Local OpenAI server",
            isLocal: true
        ),
        CustomProviderPreset(
            id: "mlx",
            name: "MLX Server",
            baseURL: "http://localhost:8080/v1",
            defaultModel: "mlx-community/Qwen2.5-7B-Instruct-4bit",
            subtitle: "Apple Silicon MLX",
            isLocal: true
        ),
        CustomProviderPreset(
            id: "openrouter",
            name: "OpenRouter",
            baseURL: "https://openrouter.ai/api/v1",
            defaultModel: "anthropic/claude-sonnet-4.5",
            subtitle: "Unified API router",
            isLocal: false
        ),
        CustomProviderPreset(
            id: "groq",
            name: "Groq",
            baseURL: "https://api.groq.com/openai/v1",
            defaultModel: "llama-3.3-70b-versatile",
            subtitle: "Low-latency inference",
            isLocal: false
        ),
        CustomProviderPreset(
            id: "deepseek",
            name: "DeepSeek",
            baseURL: "https://api.deepseek.com/v1",
            defaultModel: "deepseek-chat",
            subtitle: "DeepSeek API",
            isLocal: false
        ),
        CustomProviderPreset(
            id: "custom",
            name: "Custom OpenAI-Compatible",
            baseURL: "https://api.example.com/v1",
            defaultModel: "",
            subtitle: "Any /v1/models + /v1/chat/completions endpoint",
            isLocal: false
        )
    ]
}

/// Represents a selectable model entry in the Model Selector popover.
struct SelectableModel: Identifiable, Hashable, Sendable {
    let id: String
    let providerKind: ProviderKind
    let title: String
    let subtitle: String
    let tierBadge: String?
    let isConfigured: Bool
    let isStarred: Bool
    let customProviderID: UUID?
    var logoAssetName: String? = nil
    var fallbackSymbol: String = "cpu"

    static var builtInAppleModels: [SelectableModel] {
        [
            SelectableModel(
                id: "apple.on_device",
                providerKind: .appleOnDevice,
                title: "On-Device",
                subtitle: "Apple Foundation Model · 8K context",
                tierBadge: "Local",
                isConfigured: true,
                isStarred: false,
                customProviderID: nil
            ),
            SelectableModel(
                id: "apple.private_cloud",
                providerKind: .applePrivateCloud,
                title: "Private Cloud",
                subtitle: AgentRuntime.hasPrivateCloudEntitlement
                    ? "Apple Private Cloud Compute · 32K context"
                    : "Requires Apple PCC entitlement",
                tierBadge: "PCC",
                isConfigured: AgentRuntime.hasPrivateCloudEntitlement,
                isStarred: false,
                customProviderID: nil
            )
        ]
    }

    static let externalProviderPlaceholders: [SelectableModel] = [
        SelectableModel(
            id: "placeholder.anthropic",
            providerKind: .anthropic,
            title: "Claude",
            subtitle: "Anthropic · Connect in Settings",
            tierBadge: nil,
            isConfigured: false,
            isStarred: false,
            customProviderID: nil
        ),
        SelectableModel(
            id: "placeholder.google_gemini",
            providerKind: .googleGemini,
            title: "Gemini",
            subtitle: "Google · Connect in Settings",
            tierBadge: nil,
            isConfigured: false,
            isStarred: false,
            customProviderID: nil
        ),
        SelectableModel(
            id: "placeholder.openai",
            providerKind: .openAI,
            title: "OpenAI",
            subtitle: "GPT models · Connect in Settings",
            tierBadge: nil,
            isConfigured: false,
            isStarred: false,
            customProviderID: nil
        )
    ]
}

@Model
final class CustomProvider {
    #Index<CustomProvider>([\.id], [\.createdAt])

    var id: UUID = UUID()
    var catalogID: String = ""
    var name: String = ""
    var kindRawValue: String = ProviderKind.custom.rawValue
    var baseURL: String = ""
    var modelIdentifier: String = ""
    var discoveredModelsRaw: String = ""
    var enabledModelsRaw: String = ""
    var starredModelsRaw: String = ""
    var isEnabled: Bool = true
    var createdAt: Date = Date()

    var kind: ProviderKind {
        get { ProviderKind(rawValue: kindRawValue) ?? .custom }
        set { kindRawValue = newValue.rawValue }
    }

    var keychainAccount: String {
        "provider.\(id.uuidString)"
    }

    var hasStoredAPIKey: Bool {
        KeychainService.hasKey(for: keychainAccount)
    }

    var isLocalEndpoint: Bool {
        let lower = baseURL.lowercased()
        return lower.contains("localhost") || lower.contains("127.0.0.1") || lower.contains("::1")
    }

    var discoveredModels: [String] {
        get {
            discoveredModelsRaw
                .split(separator: "\n")
                .map(String.init)
                .filter { !$0.isEmpty }
        }
        set {
            discoveredModelsRaw = newValue.joined(separator: "\n")
        }
    }

    var enabledModels: [String] {
        get {
            enabledModelsRaw
                .split(separator: "\n")
                .map(String.init)
                .filter { !$0.isEmpty }
        }
        set {
            enabledModelsRaw = newValue.joined(separator: "\n")
        }
    }

    var starredModels: [String] {
        get {
            starredModelsRaw
                .split(separator: "\n")
                .map(String.init)
                .filter { !$0.isEmpty }
        }
        set {
            starredModelsRaw = newValue.joined(separator: "\n")
        }
    }

    var enabledModelSet: Set<String> {
        let enabled = enabledModels
        if enabled.isEmpty {
            let trimmed = modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [trimmed]
        }
        return Set(enabled)
    }

    var starredModelSet: Set<String> {
        Set(starredModels)
    }

    /// The effective list of models exposed to the chat Model Selector (starred first).
    var effectiveActiveModelIDs: [String] {
        let enabled = enabledModels
        let baseList: [String]
        if !enabled.isEmpty {
            baseList = enabled
        } else {
            let trimmed = modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            baseList = trimmed.isEmpty ? [] : [trimmed]
        }
        if starredModelsRaw.isEmpty {
            return baseList
        }
        let starredSet = Set(starredModels)
        let starred = baseList.filter { starredSet.contains($0) }
        let unstarred = baseList.filter { !starredSet.contains($0) }
        return starred + unstarred
    }

    func isModelEnabled(_ modelID: String) -> Bool {
        if enabledModelsRaw.isEmpty {
            return modelID == modelIdentifier
        }
        return enabledModels.contains(modelID)
    }

    func setModel(_ modelID: String, enabled: Bool) {
        var current = enabledModels
        if current.isEmpty, !modelIdentifier.isEmpty {
            current = [modelIdentifier]
        }
        if enabled {
            if !current.contains(modelID) {
                current.append(modelID)
            }
            if modelIdentifier.isEmpty {
                modelIdentifier = modelID
            }
        } else {
            current.removeAll { $0 == modelID }
            if modelIdentifier == modelID, let next = current.first {
                modelIdentifier = next
            }
        }
        enabledModels = current
    }

    func isModelStarred(_ modelID: String) -> Bool {
        guard !starredModelsRaw.isEmpty else { return false }
        return starredModels.contains(modelID)
    }

    func toggleStar(for modelID: String) {
        var current = starredModels
        if let idx = current.firstIndex(of: modelID) {
            current.remove(at: idx)
        } else {
            current.append(modelID)
            if !isModelEnabled(modelID) {
                setModel(modelID, enabled: true)
            }
        }
        starredModels = current
    }

    var isReadyForUse: Bool {
        guard isEnabled else { return false }
        let hasModel = !enabledModelsRaw.isEmpty || !modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if kind.requiresAPIKey {
            return hasStoredAPIKey && hasModel
        }
        return !baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && hasModel
    }

    /// O(1) lookup for the active model pill without allocating hundreds of `SelectableModel` values.
    func selectableModel(forCompositeID compositeID: String) -> SelectableModel? {
        let prefix = "custom.\(id.uuidString)::"
        guard compositeID.hasPrefix(prefix), isReadyForUse else { return nil }
        let modelID = String(compositeID.dropFirst(prefix.count))
        guard !modelID.isEmpty else { return nil }
        let displayProvider = name.isEmpty ? kind.displayName : name
        return SelectableModel(
            id: compositeID,
            providerKind: kind,
            title: modelID,
            subtitle: displayProvider,
            tierBadge: nil,
            isConfigured: true,
            isStarred: false,
            customProviderID: id,
            logoAssetName: resolvedLogoAssetName,
            fallbackSymbol: isLocalEndpoint ? "desktopcomputer" : "cpu"
        )
    }

    var resolvedLogoAssetName: String? {
        if !catalogID.isEmpty, let asset = ProviderCatalog.logoAsset(for: catalogID, name: name) {
            return asset
        }
        switch kind {
        case .anthropic: return "LogoClaude"
        case .googleGemini: return "LogoGemini"
        case .openAI: return "LogoOpenAI"
        default:
            return ProviderCatalog.logoAsset(for: name.lowercased(), name: name)
        }
    }

    var activeSelectableModels: [SelectableModel] {
        guard isReadyForUse else { return [] }
        let displayProvider = name.isEmpty ? kind.displayName : name
        let starredSet = Set(starredModels)
        let logoAsset = resolvedLogoAssetName
        let fallback = isLocalEndpoint ? "desktopcomputer" : "cpu"
        return effectiveActiveModelIDs.map { modelID in
            SelectableModel(
                id: "custom.\(id.uuidString)::\(modelID)",
                providerKind: kind,
                title: modelID,
                subtitle: displayProvider,
                tierBadge: nil,
                isConfigured: true,
                isStarred: starredSet.contains(modelID),
                customProviderID: id,
                logoAssetName: logoAsset,
                fallbackSymbol: fallback
            )
        }
    }

    init(
        name: String,
        kind: ProviderKind = .custom,
        baseURL: String = "",
        modelIdentifier: String = "",
        isEnabled: Bool = true,
        catalogID: String = ""
    ) {
        self.id = UUID()
        self.catalogID = catalogID
        self.name = name
        self.kindRawValue = kind.rawValue
        self.baseURL = baseURL.isEmpty ? kind.defaultBaseURL : baseURL
        let resolvedModel = modelIdentifier.isEmpty ? kind.defaultModelID : modelIdentifier
        self.modelIdentifier = resolvedModel
        self.discoveredModelsRaw = ""
        self.enabledModelsRaw = resolvedModel
        self.starredModelsRaw = ""
        self.isEnabled = isEnabled
        self.createdAt = Date()
    }
}
