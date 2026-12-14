import Foundation

/// Host platform class used to enforce mobile Jetsam safety caps alongside catalog thresholds.
public enum LocalLLMPlatform: String, Codable, Equatable, Sendable {
    case iPhone
    case iPad
    case desktop
    case other

    public var isMobile: Bool {
        self == .iPhone || self == .iPad
    }
}

/// Pure hardware facts passed into `LocalLLMTierSelector` so selection rules never query the OS directly.
public struct LocalLLMHardwareProfile: Codable, Equatable, Sendable {
    public let platform: LocalLLMPlatform
    public let totalRamGiB: Double
    public let freeRamGiB: Double?
    public let vramGiB: Double?
    public let freeDiskGiB: Double
    /// On iOS/iPadOS, bytes reported by `os_proc_available_memory()` converted to GiB (`nil` when unavailable or 0).
    public let jetsamHeadroomGiB: Double?

    public init(
        platform: LocalLLMPlatform,
        totalRamGiB: Double,
        freeRamGiB: Double?,
        vramGiB: Double? = nil,
        freeDiskGiB: Double,
        jetsamHeadroomGiB: Double? = nil
    ) {
        self.platform = platform
        self.totalRamGiB = totalRamGiB
        self.freeRamGiB = freeRamGiB
        self.vramGiB = vramGiB
        self.freeDiskGiB = freeDiskGiB
        self.jetsamHeadroomGiB = jetsamHeadroomGiB
    }

    /// Effective available host memory for model selection.
    /// On iOS/iPadOS, if both `jetsamHeadroomGiB` and `freeRamGiB` are present, takes the stricter minimum
    /// so selection never exceeds Jetsam limits.
    public var effectiveFreeRamGiB: Double? {
        switch (freeRamGiB, jetsamHeadroomGiB) {
        case let (free?, jetsam?):
            return min(free, jetsam)
        case let (free?, nil):
            return free
        case let (nil, jetsam?):
            return jetsam
        case (nil, nil):
            return nil
        }
    }
}

/// Runtime llama.cpp / OpenAI-compatible inference parameters derived from a selected tier.
public struct LocalLLMRuntimeConfig: Equatable, Sendable {
    public let ctxSize: Int
    public let kvCache: String
    public let flashAttn: Bool
    public let thinkingBudget: Int
    public let temperature: Double

    public init(
        ctxSize: Int,
        kvCache: String,
        flashAttn: Bool,
        thinkingBudget: Int,
        temperature: Double
    ) {
        self.ctxSize = ctxSize
        self.kvCache = kvCache
        self.flashAttn = flashAttn
        self.thinkingBudget = thinkingBudget
        self.temperature = temperature
    }

    /// CLI flags for llama.cpp / llama-server matching `summary_harness.py`.
    public var llamaFlags: [String] {
        var args: [String] = ["-c", String(ctxSize)]
        if !kvCache.isEmpty && kvCache.lowercased() != "f16" {
            args.append(contentsOf: ["-ctk", kvCache, "-ctv", kvCache])
        }
        args.append(contentsOf: ["-fa", flashAttn ? "on" : "off"])
        if thinkingBudget == 0 {
            args.append(contentsOf: ["--reasoning", "off", "--reasoning-budget", "0"])
        } else {
            args.append(contentsOf: [
                "--reasoning", "on",
                "--reasoning-budget", String(thinkingBudget),
                "--reasoning-format", "deepseek",
            ])
        }
        return args
    }

    /// Request-level `chat_template_kwargs` payload for OpenAI-compatible servers.
    public var chatTemplateKwargs: [String: Bool] {
        ["enable_thinking": thinkingBudget != 0]
    }

    /// Output token budget including reasoning tokens when `thinkingBudget > 0`.
    public func effectiveMaxTokens(baseMaxTokens: Int) -> Int {
        baseMaxTokens + (thinkingBudget > 0 ? thinkingBudget : 0)
    }
}

/// Result of hardware-adaptive tier selection.
public struct LocalLLMTierSelection: Equatable, Sendable {
    public static let unknownRamTierID = "unknown-ram"
    public static let constrainedTierID = "cloud-or-too-constrained"

    public let tierId: String
    public let rank: Int?
    public let label: String
    public let recommendedModelId: String?
    public let quant: String?
    public let runtimeConfig: LocalLLMRuntimeConfig?
    public let hardware: LocalLLMHardwareProfile
    public let downgradeReason: String?

    public var isLocalLLMEnabled: Bool {
        recommendedModelId != nil
    }

    public init(
        tierId: String,
        rank: Int?,
        label: String,
        recommendedModelId: String?,
        quant: String?,
        runtimeConfig: LocalLLMRuntimeConfig?,
        hardware: LocalLLMHardwareProfile,
        downgradeReason: String? = nil
    ) {
        self.tierId = tierId
        self.rank = rank
        self.label = label
        self.recommendedModelId = recommendedModelId
        self.quant = quant
        self.runtimeConfig = runtimeConfig
        self.hardware = hardware
        self.downgradeReason = downgradeReason
    }
}

/// Pure, deterministic 3-tier hardware-adaptive local LLM selector.
public enum LocalLLMTierSelector {
    /// Minimum physical memory (GiB) required on iPadOS before Tier 2 (`balanced`) may be considered.
    public static let iPadBalancedMinTotalRamGiB: Double = 12.0

    /// Selects the highest-ranked eligible tier for `hardware` from `catalog`.
    ///
    /// Rules (per `contract/LOCAL-LLM-TIERS.md` and D-1460 iOS platform notes):
    /// - Walks tiers in descending `rank` order (3 -> 2 -> 1).
    /// - Requires `freeDiskGiB >= tier.minDiskGiB`.
    /// - On `.iPhone`: caps to Tier 1 (`low-ram`, rank <= 1) with `q8_0` KV cache and enforces Jetsam headroom.
    /// - On `.iPad`: caps to Tier 2 (`balanced`, rank <= 2) ONLY when `totalRamGiB >= 12.0` and memory/Jetsam
    ///   headroom permits; otherwise caps to Tier 1 (`low-ram`). Never selects Tier 3 (`near-luna`).
    /// - On `.desktop`/`.other`: selects highest tier where `freeRamGiB >= minFreeRamGiB` OR `vramGiB >= minVramGiB`.
    /// - When a tier is GPU-backed (`vramGiB >= minVramGiB`), KV-cache promotion (`f16` vs `q8_0`) checks `vramGiB`
    ///   against `highVramThresholdGiB ?? highRamThresholdGiB` rather than host RAM.
    public static func select(
        hardware: LocalLLMHardwareProfile,
        catalog: LocalLLMTierCatalog = .bundled
    ) -> LocalLLMTierSelection {
        let sortedTiers = catalog.tiers.sorted { $0.rank > $1.rank }
        let effectiveRam = hardware.effectiveFreeRamGiB
        var downgradeReason: String?

        var chosen: LocalLLMTier?
        for tier in sortedTiers {
            if hardware.freeDiskGiB < tier.minDiskGiB {
                downgradeReason = downgradeReason ?? "insufficient_disk"
                continue
            }

            if !platformAllows(tier: tier, hardware: hardware, downgradeReason: &downgradeReason) {
                continue
            }

            let ramOk = effectiveRam.map { $0 >= tier.minFreeRamGiB } ?? false
            let vramOk: Bool = {
                guard let minVram = tier.minVramGiB, let vram = hardware.vramGiB else { return false }
                return vram >= minVram
            }()

            if ramOk || vramOk {
                chosen = tier
                break
            } else {
                downgradeReason = downgradeReason ?? "insufficient_memory"
            }
        }

        guard let tier = chosen else {
            let unknownRam = effectiveRam == nil && hardware.vramGiB == nil
            return LocalLLMTierSelection(
                tierId: unknownRam ? LocalLLMTierSelection.unknownRamTierID : LocalLLMTierSelection.constrainedTierID,
                rank: nil,
                label: unknownRam
                    ? "Available RAM unknown on this platform"
                    : "Insufficient local RAM/disk for Tier 1",
                recommendedModelId: nil,
                quant: nil,
                runtimeConfig: nil,
                hardware: hardware,
                downgradeReason: unknownRam ? "unknown_ram" : (downgradeReason ?? "below_tier_1_floor")
            )
        }

        let model = tier.defaultModel
        var kvCache = model.kvCache
        var recommendedModelId = model.id

        let gpuBacked: Bool = {
            guard let minVram = tier.minVramGiB, let vram = hardware.vramGiB else { return false }
            return vram >= minVram
        }()

        // KV-cache promotion (`f16` vs `q8_0`): never promote on iPhone.
        if hardware.platform != .iPhone, let highKv = model.kvCacheHighRam {
            let backingMemory = gpuBacked ? hardware.vramGiB : effectiveRam
            let threshold = gpuBacked
                ? (model.highVramThresholdGiB ?? model.highRamThresholdGiB)
                : model.highRamThresholdGiB
            if let backingMemory, let threshold, backingMemory >= threshold {
                kvCache = highKv
                if let highId = model.idHighRam {
                    recommendedModelId = highId
                }
            }
        }

        let runtimeConfig = LocalLLMRuntimeConfig(
            ctxSize: model.ctxSize,
            kvCache: kvCache,
            flashAttn: model.flashAttn,
            thinkingBudget: model.thinkingBudget,
            temperature: model.temperature
        )

        return LocalLLMTierSelection(
            tierId: tier.id,
            rank: tier.rank,
            label: tier.label,
            recommendedModelId: recommendedModelId,
            quant: model.quant,
            runtimeConfig: runtimeConfig,
            hardware: hardware,
            downgradeReason: downgradeReason
        )
    }

    private static func platformAllows(
        tier: LocalLLMTier,
        hardware: LocalLLMHardwareProfile,
        downgradeReason: inout String?
    ) -> Bool {
        switch hardware.platform {
        case .iPhone:
            if tier.rank > 1 {
                downgradeReason = downgradeReason ?? "ios_phone_capped_to_tier_1"
                return false
            }
            if let jetsam = hardware.jetsamHeadroomGiB, jetsam < tier.defaultModel.peakRssGiB {
                downgradeReason = "jetsam_headroom_exceeded"
                return false
            }
            return true

        case .iPad:
            if tier.rank > 2 {
                downgradeReason = downgradeReason ?? "ipados_capped_below_tier_3"
                return false
            }
            if tier.rank == 2 && hardware.totalRamGiB < iPadBalancedMinTotalRamGiB {
                downgradeReason = downgradeReason ?? "ipados_under_12gb_capped_to_tier_1"
                return false
            }
            if let jetsam = hardware.jetsamHeadroomGiB, jetsam < tier.defaultModel.peakRssGiB {
                downgradeReason = downgradeReason ?? "jetsam_headroom_exceeded"
                return false
            }
            return true

        case .desktop, .other:
            return true
        }
    }
}
