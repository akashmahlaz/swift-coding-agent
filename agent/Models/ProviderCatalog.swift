//
//  ProviderCatalog.swift
//  agent
//

import Foundation
import Observation

nonisolated enum ProviderCategory: String, CaseIterable, Identifiable, Sendable {
    case frontier = "frontier"
    case inference = "inference"
    case routers = "routers"
    case cloud = "cloud"
    case regional = "regional"
    case local = "local"
    case codingSearch = "coding_search"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .frontier: return "Frontier Labs"
        case .inference: return "Fast Inference"
        case .routers: return "Routers & Gateways"
        case .cloud: return "Cloud & Enterprise"
        case .regional: return "Global & Regional"
        case .local: return "Local & Mac"
        case .codingSearch: return "Coding & Search"
        }
    }

    var shortTitle: String {
        switch self {
        case .frontier: return "Frontier"
        case .inference: return "Inference"
        case .routers: return "Routers"
        case .cloud: return "Cloud"
        case .regional: return "Global"
        case .local: return "Local"
        case .codingSearch: return "Coding"
        }
    }
}

nonisolated struct ProviderCatalogEntry: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let subtitle: String
    let category: ProviderCategory
    let kind: ProviderKind
    let baseURL: String
    let defaultModel: String
    let logoAssetName: String?
    let fallbackSymbol: String
    let isLocal: Bool
    let modelCount: Int
    let keywords: [String]

    init(
        id: String,
        name: String,
        subtitle: String,
        category: ProviderCategory,
        kind: ProviderKind = .custom,
        baseURL: String,
        defaultModel: String = "",
        logoAssetName: String? = nil,
        fallbackSymbol: String = "cpu",
        isLocal: Bool = false,
        modelCount: Int = 0,
        keywords: [String] = []
    ) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
        self.category = category
        self.kind = kind
        self.baseURL = baseURL
        self.defaultModel = defaultModel
        self.logoAssetName = logoAssetName
        self.fallbackSymbol = fallbackSymbol
        self.isLocal = isLocal
        self.modelCount = modelCount
        self.keywords = keywords
    }

    func matches(query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return true }
        if name.localizedCaseInsensitiveContains(q) { return true }
        if subtitle.localizedCaseInsensitiveContains(q) { return true }
        if id.localizedCaseInsensitiveContains(q) { return true }
        if baseURL.localizedCaseInsensitiveContains(q) { return true }
        if defaultModel.localizedCaseInsensitiveContains(q) { return true }
        if category.title.localizedCaseInsensitiveContains(q) { return true }
        return keywords.contains { $0.localizedCaseInsensitiveContains(q) }
    }
}

/// Live + bundled AI provider catalog.
/// Ships with curated flagship & local Mac providers offline, and syncs the full 200+ provider
/// open-source registry from models.dev/api.json while mapping brands to bundled official SVGs.
@MainActor
@Observable
final class ProviderCatalogStore {
    static let shared = ProviderCatalogStore()

    private(set) var entries: [ProviderCatalogEntry] = ProviderCatalog.bundled
    private(set) var isSyncing: Bool = false
    private(set) var hasSyncedRemote: Bool = false
    private(set) var lastSyncError: String?

    private static let cacheFileURL: URL = {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return dir.appendingPathComponent("models_dev_providers_cache.json")
    }()

    private init() {
        loadCachedRemoteCatalog()
    }

    func entry(id: String) -> ProviderCatalogEntry? {
        guard !id.isEmpty else { return nil }
        return entries.first(where: { $0.id == id })
            ?? ProviderCatalog.bundled.first(where: { $0.id == id })
    }

    func entry(for provider: CustomProvider) -> ProviderCatalogEntry? {
        if !provider.catalogID.isEmpty, let matched = entry(id: provider.catalogID) {
            return matched
        }
        switch provider.kind {
        case .anthropic: return entry(id: "anthropic")
        case .googleGemini: return entry(id: "google")
        case .openAI: return entry(id: "openai")
        default:
            let lowerName = provider.name.lowercased()
            let lowerURL = provider.baseURL.lowercased()
            return entries.first { item in
                item.name.lowercased() == lowerName ||
                (!item.baseURL.isEmpty && lowerURL == item.baseURL.lowercased())
            }
        }
    }

    func syncIfNeeded(force: Bool = false) async {
        guard !isSyncing else { return }
        if hasSyncedRemote && !force { return }
        isSyncing = true
        lastSyncError = nil
        defer { isSyncing = false }

        guard let url = URL(string: "https://models.dev/api.json") else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 18
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await AgentHTTPClient.shortSession.data(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                lastSyncError = "Registry HTTP \(http.statusCode)"
                return
            }
            let parsed = ProviderCatalog.parseModelsDevJSON(data)
            if !parsed.isEmpty {
                entries = ProviderCatalog.merge(bundled: ProviderCatalog.bundled, remote: parsed)
                hasSyncedRemote = true
                try? data.write(to: Self.cacheFileURL, options: .atomic)
            }
        } catch {
            lastSyncError = error.localizedDescription
        }
    }

    private func loadCachedRemoteCatalog() {
        guard let data = try? Data(contentsOf: Self.cacheFileURL) else { return }
        let parsed = ProviderCatalog.parseModelsDevJSON(data)
        if !parsed.isEmpty {
            entries = ProviderCatalog.merge(bundled: ProviderCatalog.bundled, remote: parsed)
        }
    }
}

nonisolated enum ProviderCatalog {
    /// Maps provider IDs / slugs to the 103 official vector SVG brand assets in Assets.xcassets.
    static let logoAssetMap: [String: String] = [
        "302ai": "Logo302AI",
        "ai21": "LogoAI21",
        "ai360": "LogoAI360",
        "aihubmix": "LogoAIHubMix",
        "aimlapi": "LogoAIML",
        "amazon-bedrock": "LogoAWSBedrock",
        "aws-bedrock": "LogoAWSBedrock",
        "amazon-nova": "LogoAWSBedrock",
        "nova": "LogoAWSBedrock",
        "aleph-alpha": "LogoAlephAlpha",
        "anthropic": "LogoClaude",
        "anyscale": "LogoAnyscale",
        "azure": "LogoAzure",
        "azure-cognitive-services": "LogoAzure",
        "azure-openai": "LogoAzure",
        "baichuan": "LogoBaichuan",
        "baidu": "LogoBaidu",
        "qianfan": "LogoBaidu",
        "baseten": "LogoBaseten",
        "cerebras": "LogoCerebras",
        "claude": "LogoClaude",
        "cloudflare-ai-gateway": "LogoCloudflare",
        "cloudflare-workers-ai": "LogoCloudflare",
        "cohere": "LogoCohere",
        "cometapi": "LogoCometAPI",
        "crusoe": "LogoCrusoe",
        "cursor": "LogoCursor",
        "databricks": "LogoDatabricks",
        "deepinfra": "LogoDeepInfra",
        "deepseek": "LogoDeepSeek",
        "digitalocean": "LogoDigitalOcean",
        "docker": "LogoDocker",
        "docker-model-runner": "LogoDocker",
        "volcengine": "LogoDoubao",
        "volcengine-coding-plan": "LogoDoubao",
        "byteplus": "LogoDoubao",
        "doubao": "LogoDoubao",
        "exa": "LogoExa",
        "fal": "LogoFal",
        "featherless": "LogoFeatherless",
        "fireworks": "LogoFireworks",
        "fireworks-ai": "LogoFireworks",
        "friendli": "LogoFriendli",
        "google": "LogoGemini",
        "google-gemini": "LogoGemini",
        "gemini": "LogoGemini",
        "github-models": "LogoGitHub",
        "github-copilot": "LogoGitHubCopilot",
        "gitee": "LogoGiteeAI",
        "moark": "LogoGiteeAI",
        "groq": "LogoGroq",
        "heroku": "LogoHeroku",
        "huawei": "LogoHuawei",
        "huawei-cloud-maas": "LogoHuawei",
        "huggingface": "LogoHuggingFace",
        "tencent": "LogoHunyuan",
        "hunyuan": "LogoHunyuan",
        "tencent-tokenhub": "LogoHunyuan",
        "hyperbolic": "LogoHyperbolic",
        "ibm": "LogoIBM",
        "watsonx": "LogoIBM",
        "infiniai": "LogoInfiniAI",
        "inflection": "LogoInflection",
        "internlm": "LogoInternLM",
        "jina": "LogoJina",
        "kluster": "LogoKluster",
        "lg": "LogoLG",
        "lmstudio": "LogoLMStudio",
        "lambda": "LogoLambda",
        "lepton": "LogoLepton",
        "liquid": "LogoLiquid",
        "llamacpp": "LogoLlamaCpp",
        "mlx-server": "LogoMLX",
        "exo-cluster": "LogoMLX",
        "meta": "LogoMeta",
        "llama": "LogoMeta",
        "minimax": "LogoMiniMax",
        "minimax-cn": "LogoMiniMax",
        "minimax-coding-plan": "LogoMiniMax",
        "mistral": "LogoMistral",
        "modal": "LogoModal",
        "modelscope": "LogoModelScope",
        "moonshotai": "LogoMoonshot",
        "moonshotai-cn": "LogoMoonshot",
        "kimi-for-coding": "LogoMoonshot",
        "naver": "LogoNaver",
        "nebius": "LogoNebius",
        "new-api": "LogoNewAPI",
        "novita": "LogoNovita",
        "novita-ai": "LogoNovita",
        "nvidia": "LogoNvidia",
        "ovhcloud": "LogoOVH",
        "ollama": "LogoOllama",
        "ollama-cloud": "LogoOllama",
        "openai": "LogoOpenAI",
        "opencode": "LogoOpenCode",
        "opencode-go": "LogoOpenCode",
        "openrouter": "LogoOpenRouter",
        "open-webui": "LogoOpenWebUI",
        "oracle": "LogoOracle",
        "oci": "LogoOracle",
        "ppio": "LogoPPIO",
        "parasail": "LogoParasail",
        "perplexity": "LogoPerplexity",
        "perplexity-agent": "LogoPerplexity",
        "poe": "LogoPoe",
        "alibaba": "LogoQwen",
        "alibaba-cn": "LogoQwen",
        "alibaba-coding-plan": "LogoQwen",
        "qwen": "LogoQwen",
        "reka": "LogoReka",
        "replicate": "LogoReplicate",
        "sakana": "LogoSakana",
        "sambanova": "LogoSambaNova",
        "scaleway": "LogoScaleway",
        "sensenova": "LogoSenseNova",
        "siliconflow": "LogoSiliconFlow",
        "siliconflow-cn": "LogoSiliconFlow",
        "snowflake": "LogoSnowflake",
        "snowflake-cortex": "LogoSnowflake",
        "spark": "LogoSpark",
        "stepfun": "LogoStepFun",
        "stepfun-cn": "LogoStepFun",
        "tavily": "LogoTavily",
        "together": "LogoTogether",
        "togetherai": "LogoTogether",
        "upstage": "LogoUpstage",
        "v0": "LogoV0",
        "vllm": "LogoVLLM",
        "venice": "LogoVenice",
        "vercel": "LogoVercel",
        "google-vertex": "LogoVertexAI",
        "google-vertex-anthropic": "LogoVertexAI",
        "vertex": "LogoVertexAI",
        "wandb": "LogoWandB",
        "coreweave": "LogoWandB",
        "xai": "LogoXAI",
        "spacexsi": "LogoXAI",
        "xiaomi": "LogoXiaomi",
        "xinference": "LogoXinference",
        "yandex": "LogoYandex",
        "yi": "LogoYi",
        "zenmux": "LogoZenMux",
        "zai": "LogoZhipu",
        "zai-coding-plan": "LogoZhipu",
        "zhipuai": "LogoZhipu",
        "zhipuai-coding-plan": "LogoZhipu"
    ]

    static func logoAsset(for id: String, name: String = "") -> String? {
        let lowerID = id.lowercased()
        if let exact = logoAssetMap[lowerID] { return exact }
        for (key, asset) in logoAssetMap {
            if lowerID.hasPrefix(key + "-") || lowerID.hasPrefix(key + "_") {
                return asset
            }
        }
        let lowerName = name.lowercased()
        if lowerName.contains("alibaba") || lowerName.contains("qwen") { return "LogoQwen" }
        if lowerName.contains("kimi") || lowerName.contains("moonshot") { return "LogoMoonshot" }
        if lowerName.contains("zhipu") || lowerName.contains("z.ai") { return "LogoZhipu" }
        if lowerName.contains("minimax") { return "LogoMiniMax" }
        if lowerName.contains("tencent") || lowerName.contains("hunyuan") { return "LogoHunyuan" }
        if lowerName.contains("volcengine") || lowerName.contains("byteplus") { return "LogoDoubao" }
        if lowerName.contains("xiaomi") { return "LogoXiaomi" }
        if lowerName.contains("stepfun") { return "LogoStepFun" }
        if lowerName.contains("vertex") { return "LogoVertexAI" }
        if lowerName.contains("bedrock") { return "LogoAWSBedrock" }
        if lowerName.contains("azure") { return "LogoAzure" }
        if lowerName.contains("cloudflare") { return "LogoCloudflare" }
        if lowerName.contains("ollama") { return "LogoOllama" }
        return nil
    }

    static func merge(bundled: [ProviderCatalogEntry], remote: [ProviderCatalogEntry]) -> [ProviderCatalogEntry] {
        var byID: [String: ProviderCatalogEntry] = [:]
        var orderedIDs: [String] = []

        for item in bundled {
            byID[item.id] = item
            orderedIDs.append(item.id)
        }

        for item in remote {
            if let existing = byID[item.id] {
                let mergedURL = existing.baseURL.isEmpty ? item.baseURL : existing.baseURL
                let mergedModel = existing.defaultModel.isEmpty ? item.defaultModel : existing.defaultModel
                let mergedCount = max(existing.modelCount, item.modelCount)
                let mergedLogo = existing.logoAssetName ?? item.logoAssetName
                let mergedSub = mergedCount > 0 ? "\(mergedCount) models · \(existing.category.shortTitle)" : existing.subtitle
                byID[item.id] = ProviderCatalogEntry(
                    id: existing.id,
                    name: existing.name,
                    subtitle: mergedSub,
                    category: existing.category,
                    kind: existing.kind,
                    baseURL: mergedURL,
                    defaultModel: mergedModel,
                    logoAssetName: mergedLogo,
                    fallbackSymbol: existing.fallbackSymbol,
                    isLocal: existing.isLocal,
                    modelCount: mergedCount,
                    keywords: Array(Set(existing.keywords + item.keywords))
                )
            } else {
                byID[item.id] = item
                orderedIDs.append(item.id)
            }
        }

        return orderedIDs.compactMap { byID[$0] }
    }

    private nonisolated struct ModelsDevProviderDTO: Decodable {
        let name: String?
        let api: String?
        let models: [String: ModelsDevEmptyModelDTO]?
    }

    private nonisolated struct ModelsDevEmptyModelDTO: Decodable {}

    nonisolated static func parseModelsDevJSON(_ data: Data) -> [ProviderCatalogEntry] {
        guard let root = try? JSONDecoder().decode([String: ModelsDevProviderDTO].self, from: data) else {
            return []
        }

        var result: [ProviderCatalogEntry] = []
        for (pid, dto) in root {
            let name = dto.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? pid
            let apiURL = dto.api?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let modelIDs = Array((dto.models ?? [:]).keys).sorted()
            let count = modelIDs.count

            let kind: ProviderKind
            switch pid {
            case "anthropic": kind = .anthropic
            case "google": kind = .googleGemini
            case "openai": kind = .openAI
            default: kind = .custom
            }

            let isLocal = apiURL.contains("localhost") || apiURL.contains("127.0.0.1") || pid == "lmstudio" || pid == "ollama"
            let category = classify(id: pid, name: name, apiURL: apiURL, isLocal: isLocal)
            let logo = logoAsset(for: pid, name: name)
            let fallback = isLocal ? "desktopcomputer" : (category == .routers ? "network" : (category == .cloud ? "cloud" : "cpu"))

            let hostLabel: String
            if let host = URL(string: apiURL)?.host, !host.isEmpty {
                hostLabel = host
            } else {
                hostLabel = category.title
            }
            let subtitle = count > 0 ? "\(count) models · \(hostLabel)" : hostLabel

            result.append(ProviderCatalogEntry(
                id: pid,
                name: name,
                subtitle: subtitle,
                category: category,
                kind: kind,
                baseURL: apiURL,
                defaultModel: modelIDs.first ?? "",
                logoAssetName: logo,
                fallbackSymbol: fallback,
                isLocal: isLocal,
                modelCount: count,
                keywords: [pid, name] + Array(modelIDs.prefix(4))
            ))
        }

        return result.sorted { a, b in
            if a.modelCount != b.modelCount {
                return a.modelCount > b.modelCount
            }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    nonisolated private static func classify(id: String, name: String, apiURL: String, isLocal: Bool) -> ProviderCategory {
        let p = id.lowercased()
        let n = name.lowercased()
        if isLocal { return .local }
        if ["anthropic", "google", "openai", "xai", "deepseek", "mistral", "meta", "cohere", "perplexity", "inception", "reflection", "arcee", "sakana", "nova", "ai21", "reka", "inflection", "liquid", "aleph-alpha"].contains(p) {
            return .frontier
        }
        if p.contains("router") || p.contains("gateway") || p.contains("proxy") || ["openrouter", "vercel", "zenmux", "aihubmix", "302ai", "aimlapi", "poe", "helicone", "portkey", "requesty", "abacus", "edenai", "cometapi", "opencode", "opencode-go"].contains(p) {
            return .routers
        }
        if ["amazon-bedrock", "google-vertex", "google-vertex-anthropic", "azure", "azure-cognitive-services", "huggingface", "digitalocean", "databricks", "nvidia", "github-copilot", "github-models", "gitlab", "snowflake", "cloudflare-workers-ai", "oracle", "ibm", "sap-ai-core", "heroku"].contains(p) {
            return .cloud
        }
        if p.hasSuffix("-cn") || p.contains("alibaba") || p.contains("moonshot") || p.contains("kimi") || p.contains("zhipu") || p.contains("zai") || p.contains("minimax") || p.contains("volcengine") || p.contains("byteplus") || p.contains("tencent") || p.contains("stepfun") || p.contains("sensenova") || p.contains("xiaomi") || p.contains("modelscope") || p.contains("sarvam") || p.contains("upstage") || p.contains("naver") || n.contains("china") {
            return .regional
        }
        if ["venice", "morph", "poolside", "v0", "cursor", "exa", "tavily", "jina"].contains(p) || p.contains("code") {
            return .codingSearch
        }
        return .inference
    }

    /// Curated offline baseline (instantly available before remote sync completes).
    static let bundled: [ProviderCatalogEntry] = [
        // Frontier Labs
        ProviderCatalogEntry(id: "anthropic", name: "Claude (Anthropic)", subtitle: "Anthropic Messages API · Claude 4.5 / 4", category: .frontier, kind: .anthropic, baseURL: "https://api.anthropic.com/v1", defaultModel: "claude-sonnet-4-5", logoAssetName: "LogoClaude", modelCount: 16, keywords: ["anthropic", "claude", "opus", "sonnet", "haiku"]),
        ProviderCatalogEntry(id: "google", name: "Google Gemini", subtitle: "Google AI Studio · Gemini 2.5 Pro & Flash", category: .frontier, kind: .googleGemini, baseURL: "https://generativelanguage.googleapis.com/v1beta", defaultModel: "gemini-2.5-pro", logoAssetName: "LogoGemini", modelCount: 36, keywords: ["google", "gemini", "aistudio", "flash", "pro"]),
        ProviderCatalogEntry(id: "openai", name: "OpenAI", subtitle: "GPT-4.1, o3 & o4-mini", category: .frontier, kind: .openAI, baseURL: "https://api.openai.com/v1", defaultModel: "gpt-4.1", logoAssetName: "LogoOpenAI", modelCount: 41, keywords: ["openai", "chatgpt", "gpt", "o3", "o4"]),
        ProviderCatalogEntry(id: "xai", name: "xAI (Grok)", subtitle: "Grok reasoning & vision models", category: .frontier, baseURL: "", defaultModel: "grok-3", logoAssetName: "LogoXAI", modelCount: 11, keywords: ["xai", "grok"]),
        ProviderCatalogEntry(id: "deepseek", name: "DeepSeek", subtitle: "DeepSeek V3 & R1 reasoning API", category: .frontier, baseURL: "https://api.deepseek.com/v1", defaultModel: "deepseek-chat", logoAssetName: "LogoDeepSeek", modelCount: 4, keywords: ["deepseek", "r1", "v3"]),
        ProviderCatalogEntry(id: "mistral", name: "Mistral AI", subtitle: "Mistral Large, Codestral & Pixtral", category: .frontier, baseURL: "", defaultModel: "mistral-large-latest", logoAssetName: "LogoMistral", modelCount: 25, keywords: ["mistral", "codestral", "europe"]),
        ProviderCatalogEntry(id: "meta", name: "Meta Llama", subtitle: "Official Meta Llama API", category: .frontier, baseURL: "", defaultModel: "Llama-4-Maverick-17B-128E-Instruct-FP8", logoAssetName: "LogoMeta", modelCount: 8, keywords: ["meta", "llama"]),
        ProviderCatalogEntry(id: "cohere", name: "Cohere", subtitle: "Command A & Command R+", category: .frontier, baseURL: "", defaultModel: "command-a-03-2025", logoAssetName: "LogoCohere", modelCount: 19, keywords: ["cohere", "command"]),
        ProviderCatalogEntry(id: "perplexity", name: "Perplexity", subtitle: "Sonar web-grounded reasoning", category: .frontier, baseURL: "", defaultModel: "sonar-pro", logoAssetName: "LogoPerplexity", modelCount: 52, keywords: ["perplexity", "sonar", "search"]),

        // Fast Inference & Routers
        ProviderCatalogEntry(id: "openrouter", name: "OpenRouter", subtitle: "Unified API for 400+ models", category: .routers, baseURL: "https://openrouter.ai/api/v1", defaultModel: "anthropic/claude-sonnet-4.5", logoAssetName: "LogoOpenRouter", modelCount: 423, keywords: ["openrouter", "router"]),
        ProviderCatalogEntry(id: "groq", name: "Groq", subtitle: "LPU ultra-low-latency inference", category: .inference, baseURL: "https://api.groq.com/openai/v1", defaultModel: "llama-3.3-70b-versatile", logoAssetName: "LogoGroq", modelCount: 13, keywords: ["groq", "lpu", "fast"]),
        ProviderCatalogEntry(id: "cerebras", name: "Cerebras", subtitle: "Wafer-scale high-speed inference", category: .inference, baseURL: "", defaultModel: "llama-3.3-70b", logoAssetName: "LogoCerebras", modelCount: 3, keywords: ["cerebras", "fast"]),
        ProviderCatalogEntry(id: "togetherai", name: "Together AI", subtitle: "Serverless open-weight cloud", category: .inference, baseURL: "", defaultModel: "meta-llama/Llama-3.3-70B-Instruct-Turbo", logoAssetName: "LogoTogether", modelCount: 21, keywords: ["together"]),
        ProviderCatalogEntry(id: "fireworks-ai", name: "Fireworks AI", subtitle: "FireAttention serverless inference", category: .inference, baseURL: "", defaultModel: "accounts/fireworks/models/deepseek-v3", logoAssetName: "LogoFireworks", modelCount: 67, keywords: ["fireworks"]),
        ProviderCatalogEntry(id: "deepinfra", name: "Deep Infra", subtitle: "Pay-per-token open model hosting", category: .inference, baseURL: "", defaultModel: "meta-llama/Llama-3.3-70B-Instruct", logoAssetName: "LogoDeepInfra", modelCount: 80, keywords: ["deepinfra"]),
        ProviderCatalogEntry(id: "vercel", name: "Vercel AI Gateway", subtitle: "Unified gateway · 450+ models", category: .routers, baseURL: "", defaultModel: "anthropic/claude-sonnet-4.5", logoAssetName: "LogoVercel", modelCount: 452, keywords: ["vercel", "gateway"]),

        // Cloud & Enterprise
        ProviderCatalogEntry(id: "amazon-bedrock", name: "Amazon Bedrock", subtitle: "AWS foundation models · 221 models", category: .cloud, baseURL: "", defaultModel: "anthropic.claude-sonnet-4-5-v1:0", logoAssetName: "LogoAWSBedrock", modelCount: 221, keywords: ["aws", "bedrock"]),
        ProviderCatalogEntry(id: "google-vertex", name: "Google Vertex AI", subtitle: "GCP Model Garden · 52 models", category: .cloud, baseURL: "", defaultModel: "google/gemini-2.5-pro", logoAssetName: "LogoVertexAI", modelCount: 52, keywords: ["google", "vertex", "gcp"]),
        ProviderCatalogEntry(id: "azure", name: "Microsoft Azure", subtitle: "Azure OpenAI & AI Foundry", category: .cloud, baseURL: "", defaultModel: "gpt-4.1", logoAssetName: "LogoAzure", modelCount: 105, keywords: ["azure", "microsoft"]),
        ProviderCatalogEntry(id: "huggingface", name: "Hugging Face", subtitle: "HF Inference Providers router", category: .cloud, baseURL: "", defaultModel: "meta-llama/Llama-3.3-70B-Instruct", logoAssetName: "LogoHuggingFace", modelCount: 111, keywords: ["huggingface", "hf"]),
        ProviderCatalogEntry(id: "nvidia", name: "NVIDIA NIM", subtitle: "NVIDIA Build & NIM microservices", category: .cloud, baseURL: "", defaultModel: "meta/llama-3.3-70b-instruct", logoAssetName: "LogoNvidia", modelCount: 32, keywords: ["nvidia", "nim"]),
        ProviderCatalogEntry(id: "github-copilot", name: "GitHub Copilot", subtitle: "GitHub Copilot API", category: .cloud, baseURL: "", defaultModel: "gpt-4.1", logoAssetName: "LogoGitHubCopilot", modelCount: 31, keywords: ["github", "copilot"]),

        // Global & Regional
        ProviderCatalogEntry(id: "alibaba", name: "Alibaba Qwen", subtitle: "DashScope International · Qwen 3", category: .regional, baseURL: "", defaultModel: "qwen-max", logoAssetName: "LogoQwen", modelCount: 51, keywords: ["alibaba", "qwen", "dashscope"]),
        ProviderCatalogEntry(id: "moonshotai", name: "Moonshot AI (Kimi)", subtitle: "Kimi K2 long-context reasoning", category: .regional, baseURL: "", defaultModel: "kimi-k2-0711-preview", logoAssetName: "LogoMoonshot", modelCount: 6, keywords: ["moonshot", "kimi"]),
        ProviderCatalogEntry(id: "zai", name: "Z.AI (GLM)", subtitle: "Zhipu GLM-5 & GLM-4.5 API", category: .regional, baseURL: "", defaultModel: "glm-5.3", logoAssetName: "LogoZhipu", modelCount: 21, keywords: ["zai", "zhipu", "glm"]),
        ProviderCatalogEntry(id: "minimax", name: "MiniMax", subtitle: "MiniMax-M1 long-context models", category: .regional, baseURL: "", defaultModel: "MiniMax-M1", logoAssetName: "LogoMiniMax", modelCount: 11, keywords: ["minimax"]),
        ProviderCatalogEntry(id: "sarvam", name: "Sarvam AI", subtitle: "Indian sovereign & multilingual LLMs", category: .regional, baseURL: "", defaultModel: "sarvam-m", fallbackSymbol: "globe.asia.australia", modelCount: 9, keywords: ["sarvam", "india", "hindi", "punjabi"]),

        // Local & Apple Silicon
        ProviderCatalogEntry(id: "ollama", name: "Ollama", subtitle: "Local Mac models · localhost:11434", category: .local, baseURL: "http://localhost:11434/v1", defaultModel: "llama3.2", logoAssetName: "LogoOllama", isLocal: true, keywords: ["ollama", "local", "mac", "offline"]),
        ProviderCatalogEntry(id: "lmstudio", name: "LM Studio", subtitle: "Local MLX & GGUF · localhost:1234", category: .local, baseURL: "http://localhost:1234/v1", defaultModel: "local-model", logoAssetName: "LogoLMStudio", isLocal: true, keywords: ["lmstudio", "local", "mlx", "gguf"]),
        ProviderCatalogEntry(id: "mlx-server", name: "Apple MLX Server", subtitle: "Native Apple Silicon mlx_lm.server", category: .local, baseURL: "http://localhost:8080/v1", defaultModel: "mlx-community/Qwen2.5-7B-Instruct-4bit", logoAssetName: "LogoMLX", isLocal: true, keywords: ["mlx", "apple silicon", "local"]),
        ProviderCatalogEntry(id: "llamacpp", name: "llama.cpp Server", subtitle: "Native Metal llama-server", category: .local, baseURL: "http://localhost:8080/v1", defaultModel: "local-gguf", logoAssetName: "LogoLlamaCpp", isLocal: true, keywords: ["llamacpp", "gguf", "local"]),
        ProviderCatalogEntry(id: "vllm", name: "vLLM", subtitle: "High-throughput local OpenAI server", category: .local, baseURL: "http://localhost:8000/v1", defaultModel: "meta-llama/Llama-3.3-70B-Instruct", logoAssetName: "LogoVLLM", isLocal: true, keywords: ["vllm", "local"]),
        ProviderCatalogEntry(id: "docker-model-runner", name: "Docker Model Runner", subtitle: "Docker Desktop local Mac GPU", category: .local, baseURL: "http://localhost:12434/engines/llama.cpp/v1", defaultModel: "ai/llama3.2", logoAssetName: "LogoDocker", isLocal: true, keywords: ["docker", "local", "mac"]),
        ProviderCatalogEntry(id: "open-webui", name: "Open WebUI", subtitle: "Self-hosted Open WebUI API", category: .local, baseURL: "http://localhost:3000/api", defaultModel: "llama3.2", logoAssetName: "LogoOpenWebUI", isLocal: true, keywords: ["openwebui", "local"]),
        ProviderCatalogEntry(id: "exo-cluster", name: "exo (Apple Silicon Cluster)", subtitle: "Distributed MLX across Macs", category: .local, baseURL: "http://localhost:52415/v1", defaultModel: "llama-3.2-3b", logoAssetName: "LogoMLX", isLocal: true, keywords: ["exo", "cluster", "apple silicon"])
    ]
}
