//
//  CoreAIModels.swift
//  agent
//

import CoreAI
import Foundation
import SwiftData

nonisolated enum CoreAIComputePreference: String, CaseIterable, Identifiable, Codable, Sendable {
    case automatic = "automatic"
    case neuralEngine = "neural_engine"
    case gpu = "gpu"
    case cpuOnly = "cpu_only"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: return "Auto"
        case .neuralEngine: return "Neural Engine"
        case .gpu: return "GPU"
        case .cpuOnly: return "CPU Only"
        }
    }

    var specializationOptions: SpecializationOptions {
        switch self {
        case .automatic:
            return .default
        case .neuralEngine:
            return SpecializationOptions(preferredComputeUnitKind: .neuralEngine)
        case .gpu:
            return SpecializationOptions(preferredComputeUnitKind: .gpu)
        case .cpuOnly:
            return .cpuOnly
        }
    }
}

nonisolated struct CoreAIAssetInspection: Sendable {
    let displayName: String
    let author: String
    let license: String
    let modelDescription: String
    let functionNames: [String]
    let computeTypes: [String]
    let storageTypes: [String]
}

nonisolated struct CoreAISpecializationResult: Sendable {
    let bookmarkData: Data
    let functionNames: [String]
    let architectureName: String
    let elapsedMs: Int
}

@Model
final class LocalCoreAIModel {
    #Index<LocalCoreAIModel>([\.id], [\.createdAt])

    var id: UUID = UUID()
    var name: String = ""
    var filePath: String = ""
    var securityBookmarkData: Data = Data()
    var specializationBookmarkData: Data? = nil
    var author: String = ""
    var license: String = ""
    var modelDescription: String = ""
    var functionNamesRaw: String = ""
    var computeTypesRaw: String = ""
    var storageTypesRaw: String = ""
    var computePreferenceRaw: String = CoreAIComputePreference.automatic.rawValue
    var isSpecialized: Bool = false
    var lastSpecializedArchitecture: String = ""
    var lastSpecializedAt: Date? = nil
    var createdAt: Date = Date()

    var computePreference: CoreAIComputePreference {
        get { CoreAIComputePreference(rawValue: computePreferenceRaw) ?? .automatic }
        set { computePreferenceRaw = newValue.rawValue }
    }

    var functionNames: [String] {
        get {
            functionNamesRaw
                .split(separator: "\n")
                .map(String.init)
                .filter { !$0.isEmpty }
        }
        set {
            functionNamesRaw = newValue.joined(separator: "\n")
        }
    }

    var computeTypes: [String] {
        get {
            computeTypesRaw
                .split(separator: "\n")
                .map(String.init)
                .filter { !$0.isEmpty }
        }
        set {
            computeTypesRaw = newValue.joined(separator: "\n")
        }
    }

    var storageTypes: [String] {
        get {
            storageTypesRaw
                .split(separator: "\n")
                .map(String.init)
                .filter { !$0.isEmpty }
        }
        set {
            storageTypesRaw = newValue.joined(separator: "\n")
        }
    }

    var selectableModelID: String {
        "coreai.\(id.uuidString)"
    }

    var asSelectableModel: SelectableModel {
        let subtitle: String
        if isSpecialized && !lastSpecializedArchitecture.isEmpty {
            subtitle = "Core AI · \(computePreference.title) · \(lastSpecializedArchitecture)"
        } else {
            subtitle = "Core AI · \(computePreference.title) · Local .aimodel"
        }
        return SelectableModel(
            id: selectableModelID,
            providerKind: .coreAI,
            title: name.isEmpty ? "Core AI Model" : name,
            subtitle: subtitle,
            tierBadge: isSpecialized ? "Ready" : "Core AI",
            isConfigured: true,
            isStarred: false,
            customProviderID: nil,
            logoAssetName: nil,
            fallbackSymbol: "cpu"
        )
    }

    init(
        name: String,
        filePath: String,
        securityBookmarkData: Data = Data(),
        author: String = "",
        license: String = "",
        modelDescription: String = "",
        functionNames: [String] = [],
        computeTypes: [String] = [],
        storageTypes: [String] = [],
        computePreference: CoreAIComputePreference = .automatic
    ) {
        self.id = UUID()
        self.name = name
        self.filePath = filePath
        self.securityBookmarkData = securityBookmarkData
        self.specializationBookmarkData = nil
        self.author = author
        self.license = license
        self.modelDescription = modelDescription
        self.functionNamesRaw = functionNames.joined(separator: "\n")
        self.computeTypesRaw = computeTypes.joined(separator: "\n")
        self.storageTypesRaw = storageTypes.joined(separator: "\n")
        self.computePreferenceRaw = computePreference.rawValue
        self.isSpecialized = false
        self.lastSpecializedArchitecture = ""
        self.lastSpecializedAt = nil
        self.createdAt = Date()
    }
}
