import Foundation

/// Machine-readable 3-tier local LLM catalog vendored verbatim from `cassini-ux/contract/local-llm-tiers.json`.
public struct LocalLLMTierCatalog: Codable, Equatable, Sendable {
    public let schemaVersion: String
    public let updatedAt: String
    public let tiers: [LocalLLMTier]
    public let summaryPrompt: String?
    public let titlePrompt: String?
    public let titlePromptStandalone: String?
    public let titleAnchorMaxChars: Int?
    public let titleOnlyModel: LocalLLMTitleOnlyModel?

    public enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case updatedAt = "updated_at"
        case tiers
        case summaryPrompt = "summary_prompt"
        case titlePrompt = "title_prompt"
        case titlePromptStandalone = "title_prompt_standalone"
        case titleAnchorMaxChars = "title_anchor_max_chars"
        case titleOnlyModel = "title_only_model"
    }

    public init(
        schemaVersion: String,
        updatedAt: String,
        tiers: [LocalLLMTier],
        summaryPrompt: String? = nil,
        titlePrompt: String? = nil,
        titlePromptStandalone: String? = nil,
        titleAnchorMaxChars: Int? = nil,
        titleOnlyModel: LocalLLMTitleOnlyModel? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.tiers = tiers
        self.summaryPrompt = summaryPrompt
        self.titlePrompt = titlePrompt
        self.titlePromptStandalone = titlePromptStandalone
        self.titleAnchorMaxChars = titleAnchorMaxChars
        self.titleOnlyModel = titleOnlyModel
    }

    /// Loads the catalog bundled with `ZirmetoEngine`.
    /// A missing or malformed bundled contract is a build defect.
    public static let bundled: LocalLLMTierCatalog = {
        let url = Bundle.module.url(forResource: "local-llm-tiers", withExtension: "json")!
        let data = try! Data(contentsOf: url)
        return try! JSONDecoder().decode(LocalLLMTierCatalog.self, from: data)
    }()

    /// Decodes a catalog from raw JSON bytes.
    public static func decode(from data: Data) throws -> LocalLLMTierCatalog {
        try JSONDecoder().decode(LocalLLMTierCatalog.self, from: data)
    }
}

public struct LocalLLMTier: Codable, Equatable, Sendable {
    public let id: String
    public let rank: Int
    public let label: String
    public let minFreeRamGiB: Double
    public let minVramGiB: Double?
    public let minDiskGiB: Double
    public let defaultModel: LocalLLMModelSpec

    public enum CodingKeys: String, CodingKey {
        case id
        case rank
        case label
        case minFreeRamGiB = "min_free_ram_gib"
        case minVramGiB = "min_vram_gib"
        case minDiskGiB = "min_disk_gib"
        case defaultModel = "default_model"
    }

    public init(
        id: String,
        rank: Int,
        label: String,
        minFreeRamGiB: Double,
        minVramGiB: Double?,
        minDiskGiB: Double,
        defaultModel: LocalLLMModelSpec
    ) {
        self.id = id
        self.rank = rank
        self.label = label
        self.minFreeRamGiB = minFreeRamGiB
        self.minVramGiB = minVramGiB
        self.minDiskGiB = minDiskGiB
        self.defaultModel = defaultModel
    }
}

public struct LocalLLMModelSpec: Codable, Equatable, Sendable {
    public let id: String
    public let idHighRam: String?
    public let family: String
    public let quant: String
    public let diskGiB: Double
    public let peakRssGiB: Double
    public let ctxSize: Int
    public let kvCache: String
    public let kvCacheHighRam: String?
    public let highRamThresholdGiB: Double?
    public let highVramThresholdGiB: Double?
    public let flashAttn: Bool
    public let thinkingBudget: Int
    public let temperature: Double

    public enum CodingKeys: String, CodingKey {
        case id
        case idHighRam = "id_high_ram"
        case family
        case quant
        case diskGiB = "disk_gib"
        case peakRssGiB = "peak_rss_gib"
        case ctxSize = "ctx_size"
        case kvCache = "kv_cache"
        case kvCacheHighRam = "kv_cache_high_ram"
        case highRamThresholdGiB = "high_ram_threshold_gib"
        case highVramThresholdGiB = "high_vram_threshold_gib"
        case flashAttn = "flash_attn"
        case thinkingBudget = "thinking_budget"
        case temperature
    }

    public init(
        id: String,
        idHighRam: String? = nil,
        family: String,
        quant: String,
        diskGiB: Double,
        peakRssGiB: Double,
        ctxSize: Int,
        kvCache: String,
        kvCacheHighRam: String? = nil,
        highRamThresholdGiB: Double? = nil,
        highVramThresholdGiB: Double? = nil,
        flashAttn: Bool,
        thinkingBudget: Int,
        temperature: Double
    ) {
        self.id = id
        self.idHighRam = idHighRam
        self.family = family
        self.quant = quant
        self.diskGiB = diskGiB
        self.peakRssGiB = peakRssGiB
        self.ctxSize = ctxSize
        self.kvCache = kvCache
        self.kvCacheHighRam = kvCacheHighRam
        self.highRamThresholdGiB = highRamThresholdGiB
        self.highVramThresholdGiB = highVramThresholdGiB
        self.flashAttn = flashAttn
        self.thinkingBudget = thinkingBudget
        self.temperature = temperature
    }
}

/// Optional standalone Stage 2 title-refinement GGUF pin from `local-llm-tiers.json` (`title_only_model`).
public struct LocalLLMTitleOnlyModel: Codable, Equatable, Sendable {
    public let id: String
    public let family: String
    public let quant: String
    public let thinkingBudget: Int
    public let downloadEnabled: Bool
    public let autoInstall: Bool
    public let cloudFallback: Bool
    public let requiresMemoryCheck: Bool
    public let requiresDiskCheck: Bool
    public let validateTitles: Bool
    public let filename: String
    public let url: String
    public let compressedBytes: Int64
    public let compressedSha256: String
    public let decodedBytes: Int64
    public let sourceSha256: String

    public enum CodingKeys: String, CodingKey {
        case id, family, quant, filename, url
        case thinkingBudget = "thinking_budget"
        case downloadEnabled = "download_enabled"
        case autoInstall = "auto_install"
        case cloudFallback = "cloud_fallback"
        case requiresMemoryCheck = "requires_memory_check"
        case requiresDiskCheck = "requires_disk_check"
        case validateTitles = "validate_titles"
        case compressedBytes = "compressed_bytes"
        case compressedSha256 = "compressed_sha256"
        case decodedBytes = "decoded_bytes"
        case sourceSha256 = "source_sha256"
    }
}
