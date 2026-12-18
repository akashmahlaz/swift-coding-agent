//
//  CoreAILanguageModel.swift
//  agent
//

import CoreAI
import Foundation
import FoundationModels

// MARK: - Core AI Hardware & Lifecycle Service

nonisolated enum CoreAIRuntimeService {
    static var deviceArchitectureName: String {
        AIModel.deviceArchitectureName
    }

    static var availableComputeUnitNames: [String] {
        let available = ComputeUnitKind.availableKinds
        var labels: [String] = []
        if available.contains(.neuralEngine) { labels.append("Neural Engine") }
        if available.contains(.gpu) { labels.append("GPU") }
        if available.contains(.cpu) { labels.append("CPU") }
        return labels
    }

    /// Inspects an unspecialized `.aimodel` or `.aimodelc` asset on disk using `AIModelAsset`
    /// without loading weights into memory.
    static func inspectAsset(at url: URL) throws -> CoreAIAssetInspection {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }

        let fallbackName = url.deletingPathExtension().lastPathComponent
        let asset = try AIModelAsset(contentsOf: url)
        let metadata = asset.metadata
        let summary = try? asset.summary(includingStatistics: false)

        let functionNames = summary?.functions.map(\.name) ?? []
        let computeTypes = summary?.computeTypes ?? []
        let storageTypes = summary?.storageTypes.map(\.typeName) ?? []

        return CoreAIAssetInspection(
            displayName: fallbackName.isEmpty ? "Core AI Model" : fallbackName,
            author: metadata.author,
            license: metadata.license,
            modelDescription: metadata.description,
            functionNames: functionNames,
            computeTypes: computeTypes,
            storageTypes: storageTypes
        )
    }

    /// Resolves a security-scoped bookmark or falls back to the stored file path.
    static func resolveFileURL(securityBookmarkData: Data, fallbackPath: String) -> URL {
        var isStale = false
        if !securityBookmarkData.isEmpty,
           let resolved = try? URL(
               resolvingBookmarkData: securityBookmarkData,
               options: [.withSecurityScope],
               relativeTo: nil,
               bookmarkDataIsStale: &isStale
           ) {
            return resolved
        }
        return URL(fileURLWithPath: fallbackPath)
    }

    /// Specializes a `.aimodel` or `.aimodelc` asset for the current Mac's Apple Silicon
    /// hardware and caches the compiled executable in `AIModelCache.default`.
    static func specialize(
        securityBookmarkData: Data,
        fallbackPath: String,
        computePreference: CoreAIComputePreference
    ) async throws -> CoreAISpecializationResult {
        let url = resolveFileURL(securityBookmarkData: securityBookmarkData, fallbackPath: fallbackPath)
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }

        let started = Date()
        let specialized = try await AIModel.specialize(
            contentsOf: url,
            options: computePreference.specializationOptions,
            cache: .default,
            cachePolicy: .default
        )
        let elapsedMs = Int(Date().timeIntervalSince(started) * 1000)

        return CoreAISpecializationResult(
            bookmarkData: specialized.bookmarkData,
            functionNames: specialized.functionNames,
            architectureName: AIModel.deviceArchitectureName,
            elapsedMs: elapsedMs
        )
    }

    /// Loads a specialized `AIModel`, preferring the instant cached `bookmarkData` path first.
    static func loadSpecializedModel(
        specializationBookmarkData: Data?,
        securityBookmarkData: Data,
        fallbackPath: String,
        computePreference: CoreAIComputePreference
    ) async throws -> (model: AIModel, loadedFromCache: Bool) {
        if let bookmark = specializationBookmarkData,
           let cached = try? AIModel(resolvingBookmark: bookmark) {
            return (cached, true)
        }

        let url = resolveFileURL(securityBookmarkData: securityBookmarkData, fallbackPath: fallbackPath)
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }

        if let existing = try? AIModelCache.default.model(
            for: url,
            options: computePreference.specializationOptions
        ) {
            return (existing, true)
        }

        let compiled = try await AIModel(
            contentsOf: url,
            options: computePreference.specializationOptions
        )
        return (compiled, false)
    }

    static func clearCache(
        specializationBookmarkData: Data?,
        securityBookmarkData: Data,
        fallbackPath: String
    ) {
        if let bookmark = specializationBookmarkData {
            try? AIModelCache.deleteEntry(referencedBy: bookmark)
        }
        let url = resolveFileURL(securityBookmarkData: securityBookmarkData, fallbackPath: fallbackPath)
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        try? AIModelCache.default.deleteEntries(for: url)
    }

    static func clearAllCaches() throws {
        try AIModelCache.default.deleteAll()
    }
}

// MARK: - Core AI Bridge into FoundationModels (LanguageModel + LanguageModelExecutor)

nonisolated struct CoreAILanguageModel: FoundationModels.LanguageModel, Sendable, Hashable {
    typealias Executor = CoreAILanguageModelExecutor

    let recordID: UUID
    let modelName: String
    let filePath: String
    let securityBookmarkData: Data
    let specializationBookmarkData: Data?
    let computePreference: CoreAIComputePreference

    var capabilities: LanguageModelCapabilities {
        LanguageModelCapabilities([])
    }

    var executorConfiguration: CoreAILanguageModelExecutor.Configuration {
        CoreAILanguageModelExecutor.Configuration(
            recordID: recordID,
            modelName: modelName,
            filePath: filePath,
            securityBookmarkData: securityBookmarkData,
            specializationBookmarkData: specializationBookmarkData,
            computePreference: computePreference
        )
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(recordID)
        hasher.combine(computePreference)
    }

    static func == (lhs: CoreAILanguageModel, rhs: CoreAILanguageModel) -> Bool {
        lhs.recordID == rhs.recordID && lhs.computePreference == rhs.computePreference
    }
}

nonisolated final class CoreAILanguageModelExecutor: FoundationModels.LanguageModelExecutor, Sendable {
    typealias Model = CoreAILanguageModel

    struct Configuration: Hashable, Sendable {
        let recordID: UUID
        let modelName: String
        let filePath: String
        let securityBookmarkData: Data
        let specializationBookmarkData: Data?
        let computePreference: CoreAIComputePreference
    }

    private let configuration: Configuration

    init(configuration: Configuration) {
        self.configuration = configuration
    }

    func prewarm(model: CoreAILanguageModel, transcript: Transcript) {
        // Specialization is explicitly managed via AIModelCache / Settings → Core AI.
    }

    nonisolated(nonsending) func respond(
        to request: LanguageModelExecutorGenerationRequest,
        model: CoreAILanguageModel,
        streamingInto channel: LanguageModelExecutorGenerationChannel
    ) async throws {
        let started = Date()
        let (aiModel, fromCache) = try await CoreAIRuntimeService.loadSpecializedModel(
            specializationBookmarkData: model.specializationBookmarkData,
            securityBookmarkData: model.securityBookmarkData,
            fallbackPath: model.filePath,
            computePreference: model.computePreference
        )

        let loadElapsedMs = Int(Date().timeIntervalSince(started) * 1000)
        let functionNames = aiModel.functionNames
        let primaryName = functionNames.contains("main") ? "main" : (functionNames.first ?? "")

        guard !primaryName.isEmpty,
              let function = try aiModel.loadFunction(named: primaryName) else {
            let text = """
            Loaded Core AI model **\(model.modelName)** on `\(CoreAIRuntimeService.deviceArchitectureName)` (\(fromCache ? "cached specialization" : "fresh specialization") in \(loadElapsedMs) ms), but the bundle does not expose any executable `InferenceFunction`.
            """
            await channel.send(
                .response(action: .appendText(text, tokenCount: max(1, text.count / 4)))
            )
            return
        }

        // Verify ComputeStream availability on this Mac
        let computeStream = ComputeStream()
        await computeStream.currentWorkCompleted()

        let descriptor = function.descriptor
        let inputSummary = descriptor.inputNames.isEmpty ? "None" : descriptor.inputNames.map { "`\($0)`" }.joined(separator: ", ")
        let stateSummary = descriptor.stateNames.isEmpty ? "None" : descriptor.stateNames.map { "`\($0)`" }.joined(separator: ", ")
        let outputSummary = descriptor.outputNames.isEmpty ? "None" : descriptor.outputNames.map { "`\($0)`" }.joined(separator: ", ")

        let report = """
        **\(model.modelName)** specialized and loaded via **Core AI** on Apple Silicon (`\(CoreAIRuntimeService.deviceArchitectureName)`).

        - **Load path**: \(fromCache ? "Instant cache hit (`AIModelCache`)" : "Specialized on-device") · \(loadElapsedMs) ms
        - **Compute preference**: \(model.computePreference.title) (\(CoreAIRuntimeService.availableComputeUnitNames.joined(separator: ", ")))
        - **Active function**: `\(descriptor.name)` (\(functionNames.count) total: \(functionNames.map { "`\($0)`" }.joined(separator: ", ")))
        - **Inputs (\(descriptor.inputCount))**: \(inputSummary)
        - **States (\(descriptor.stateNames.count))**: \(stateSummary)
        - **Outputs (\(descriptor.outputCount))**: \(outputSummary)

        This `.aimodel` exposes raw tensor (`NDArray`) I/O via `InferenceFunction` rather than a built-in tokenizer. To chat with local text LLMs in natural language, connect Ollama, LM Studio, or MLX Server in **Settings → Providers**, or pair this `.aimodel` with a Core AI Foundation Models language adapter.
        """

        await channel.send(
            .response(action: .appendText(report, tokenCount: max(1, report.count / 4)))
        )
    }
}
