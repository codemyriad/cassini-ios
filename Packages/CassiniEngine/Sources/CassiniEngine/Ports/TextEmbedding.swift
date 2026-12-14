import Foundation
import CassiniNotebook

/// Port for local text embedding inference (`embeddinggemma-2-text-int8`, D119.1; `contract/SEMANTIC-SEARCH.md`).
///
/// Implementations run batch-size-1 inference off the UI thread, quantize 768d float32 outputs into 256d MRL
/// signed `Int8` vectors (`SemanticVectorMath.quantize`), and release native session memory immediately on `unload()`.
public protocol TextEmbeddingProvider: Sendable {
    /// Immutable catalog `source_sha256` revision of the installed embedding model, or `nil` when unavailable
    /// (e.g., model not yet published/installed). When `nil`, search operates in lexical-only mode.
    func modelRevision() async -> String?

    /// Complete prompted token count for `passage` (BOS + `"title: none | text: "` + passage + EOS).
    /// When the tokenizer is unavailable, returns a conservative fallback word count + prefix overhead.
    func passageTokenCount(_ passage: String) async -> Int

    /// Embeds a single passage (`"title: none | text: " + passage`) into a 256d MRL `Int8` vector.
    /// Returns `nil` when the model is unavailable, the passage exceeds 512 tokens, or output is nonfinite/zero.
    func embedPassage(_ passage: String) async throws -> [Int8]?

    /// Embeds a single query (`"task: search result | query: " + trimmedQuery`) into a 256d MRL `Int8` vector.
    /// Returns `nil` when the model is unavailable, the query is empty or exceeds 512 tokens, or output is invalid.
    func embedQuery(_ query: String) async throws -> [Int8]?

    /// Releases the native ONNX Runtime session and its arena memory immediately.
    func unload() async
}

/// Resource and thermal pressure signals that suspend background semantic indexing on mobile (D119 / D75.1).
public struct SemanticIndexPressure: Sendable {
    public enum SuspendReason: Hashable, Sendable {
        case preemptedForAudioWork
        case backgrounded
        case thermal
        case lowMemoryHeadroom
        case physicalMemoryFloor
        case memoryWarning
    }

    /// D75.1 3 GB iOS device class floor (same threshold as `PrecomputePressure.minimumPhysicalMemoryBytes`).
    public static let minimumPhysicalMemoryBytes: UInt64 = 2 << 30
    /// Minimum available memory headroom before loading the ~0.35–0.45 GB int8 embedding session (D119.1).
    public static let minimumAvailableMemoryBytes: Int64 = 384 << 20

    public var thermalState: @Sendable () -> ProcessInfo.ThermalState
    public var availableMemory: @Sendable () -> Int64?
    public var physicalMemory: @Sendable () -> UInt64
    public var isMemoryWarningActive: @Sendable () -> Bool
    public var isBackgrounded: @Sendable () -> Bool

    public init(
        thermalState: @escaping @Sendable () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState },
        availableMemory: @escaping @Sendable () -> Int64? = { nil },
        physicalMemory: @escaping @Sendable () -> UInt64 = { ProcessInfo.processInfo.physicalMemory },
        isMemoryWarningActive: @escaping @Sendable () -> Bool = { false },
        isBackgrounded: @escaping @Sendable () -> Bool = { false }
    ) {
        self.thermalState = thermalState
        self.availableMemory = availableMemory
        self.physicalMemory = physicalMemory
        self.isMemoryWarningActive = isMemoryWarningActive
        self.isBackgrounded = isBackgrounded
    }

    public func suspendReason(preempted: Bool, backgrounded: Bool = false) -> SuspendReason? {
        if preempted { return .preemptedForAudioWork }
        if backgrounded || isBackgrounded() { return .backgrounded }
        if isMemoryWarningActive() { return .memoryWarning }
        if thermalState().rawValue >= ProcessInfo.ThermalState.serious.rawValue { return .thermal }
        if physicalMemory() < Self.minimumPhysicalMemoryBytes { return .physicalMemoryFloor }
        if let free = availableMemory(), free > 0, free < Self.minimumAvailableMemoryBytes {
            return .lowMemoryHeadroom
        }
        return nil
    }
}
