import Foundation

/// Machine-readable 3-tier local LLM catalog vendored verbatim from `cassini-ux/contract/local-llm-tiers.json`.
public struct LocalLLMTierCatalog: Codable, Equatable, Sendable {
    public let schemaVersion: String
    public let updatedAt: String
    public let tiers: [LocalLLMTier]

    public enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case updatedAt = "updated_at"
        case tiers
    }

    public init(schemaVersion: String, updatedAt: String, tiers: [LocalLLMTier]) {
        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.tiers = tiers
    }

    /// Loads the catalog bundled with `CassiniEngine`.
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
