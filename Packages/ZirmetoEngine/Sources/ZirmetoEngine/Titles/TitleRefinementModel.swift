import Foundation

/// A local model that could refine titles, with the facts that decide whether it may.
public struct TitleRefinementModel: Sendable {
    public enum Path: Hashable, Sendable {
        /// A small model downloaded only for titles.
        case titleOnly
        /// The summary model of the device's tier (`LocalLLMTierSelector`), already installed for summaries.
        case existingTier
    }

    public var id: String
    public var path: Path
    /// Every byte installing it for titles adds, runtime and tokenizer included; nil when not measured.
    public var additionalBytes: Int64?
    /// The person pressed Download for this model.
    public var consented: Bool
    public var installed: Bool
    /// Its exact file has a published pin (cassini-ux `contract/MODELS.md`).
    public var pinned: Bool
    /// The device has the memory to run it now.
    public var fits: Bool
    public var contextSize: Int
    /// Loads the model. Releasing the backend unloads it.
    public var load: @Sendable () async throws -> any LocalLLMBackend

    public init(id: String, path: Path, additionalBytes: Int64?, consented: Bool, installed: Bool, pinned: Bool, fits: Bool,
                contextSize: Int, load: @escaping @Sendable () async throws -> any LocalLLMBackend) {
        self.id = id; self.path = path; self.additionalBytes = additionalBytes; self.consented = consented
        self.installed = installed; self.pinned = pinned; self.fits = fits; self.contextSize = contextSize; self.load = load
    }
}

/// Which model refines titles. There is no cloud path, and nothing here starts a download.
public enum TitleRefinementPolicy {
    /// What a title-only model should add to the phone at most, and what it may never exceed (decimal bytes, D-1527).
    public static let targetBytes: Int64 = 300_000_000
    public static let maximumBytes: Int64 = 600_000_000
    /// Minimum available memory headroom required to load the optional title-only model (decimal 1.2 GB).
    public static let titleOnlyMinimumAvailableMemoryBytes: Int64 = 1_200_000_000

    /// Returns true only when available memory is known and meets the title-only headroom floor.
    /// Unknown (`nil`) or insufficient memory never permits loading the model.
    public static func fitsTitleOnlyModel(availableMemoryBytes: Int64?) -> Bool {
        guard let availableMemoryBytes else { return false }
        return availableMemoryBytes >= titleOnlyMinimumAvailableMemoryBytes
    }

    public static func isEligible(_ model: TitleRefinementModel) -> Bool {
        guard model.consented, model.installed, model.pinned, model.fits, let bytes = model.additionalBytes else { return false }
        return switch model.path {
        case .titleOnly: bytes > 0 && bytes <= maximumBytes
        case .existingTier: bytes == 0
        }
    }

    /// The smallest footprint first: a title-only model within the target, one within the ceiling, then the summary model.
    public static func choose(_ models: [TitleRefinementModel]) -> TitleRefinementModel? {
        func rank(_ model: TitleRefinementModel) -> Int {
            switch model.path {
            case .titleOnly: (model.additionalBytes ?? .max) <= targetBytes ? 0 : 1
            case .existingTier: 2
            }
        }
        return models.filter(isEligible).min { (rank($0), $0.additionalBytes ?? 0) < (rank($1), $1.additionalBytes ?? 0) }
    }
}
