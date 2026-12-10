import CryptoKit
import Foundation
import CassiniNotebook

/// One recording's cached `turn-1` passages and packed `256d × int8` vectors, keyed by `EmbedKey`.
public struct CachedRecordingIndex: Hashable, Sendable {
    public var recordingID: String
    public var embedKey: String
    public var passages: [SemanticPassage]
    /// For each passage (by index in `passages`), the slot index into `packedVectors` (each slot is 256 bytes),
    /// or `nil` when that passage has no dense vector (lexical-only / over-budget / nonfinite output).
    public var vectorSlots: [Int?]
    /// Contiguous `vectorCount * 256` signed bytes for brute-force SIMD cosine scanning.
    public var packedVectors: [Int8]

    public init(
        recordingID: String,
        embedKey: String,
        passages: [SemanticPassage],
        vectorSlots: [Int?],
        packedVectors: [Int8]
    ) {
        self.recordingID = recordingID
        self.embedKey = embedKey
        self.passages = passages
        self.vectorSlots = vectorSlots
        self.packedVectors = packedVectors
    }

    public var vectorCount: Int { packedVectors.count / SemanticSearchContract.mrlDimension }

    /// Computes exact SIMD cosine similarity between `queryVector` and the passage at `passageIndex`, if dense-indexed.
    public func cosine(at passageIndex: Int, queryVector: [Int8]) -> Double? {
        guard passageIndex >= 0, passageIndex < vectorSlots.count,
              let slot = vectorSlots[passageIndex] else { return nil }
        let byteOffset = slot * SemanticSearchContract.mrlDimension
        guard byteOffset >= 0, byteOffset + SemanticSearchContract.mrlDimension <= packedVectors.count else {
            return nil
        }
        return packedVectors.withUnsafeBufferPointer { vecBuf in
            queryVector.withUnsafeBufferPointer { qBuf in
                SemanticVectorMath.cosine(vecBuf.baseAddress! + byteOffset, qBuf.baseAddress!)
            }
        }
    }
}

/// Private, backup-excluded, file-protected derived local cache for semantic search (`contract/SEMANTIC-SEARCH.md`).
///
/// Partitioned by library (SHA-256 of library root), recording ID, and `EmbedKey`. Never stored inside synced
/// libraries, `.meeting` bundles, or `.opus` payloads.
public struct SemanticSearchCache: Sendable {
    private static let magic: [UInt8] = Array("CSSEM001".utf8)
    private static let fileExtension = "semidx"

    private struct MetadataPayload: Codable {
        let recordingID: String
        let embedKey: String
        let passages: [SemanticPassage]
        let vectorSlots: [Int?]
        let vectorCount: Int
    }

    public let directory: URL

    /// Creates a cache directory partitioned by `libraryRoot` under `cacheRoot` (default: `Caches/CassiniSemanticSearch`).
    public init(libraryRoot: URL, cacheRoot: URL = Self.defaultCacheRoot) throws {
        let libraryHash = SemanticSearchContract.sha256Hex(Data(libraryRoot.standardizedFileURL.path.utf8))
        let dir = cacheRoot.appendingPathComponent(libraryHash, isDirectory: true)
        try Self.prepareProtectedDirectory(dir)
        self.directory = dir
    }

    /// Creates a cache directly at `directory` (for isolated unit tests).
    public init(directory: URL) throws {
        try Self.prepareProtectedDirectory(directory)
        self.directory = directory
    }

    public static var defaultCacheRoot: URL {
        URL.cachesDirectory.appendingPathComponent("CassiniSemanticSearch", isDirectory: true)
    }

    public func fileURL(for recordingID: String) -> URL {
        // Hash the recording ID for filesystem safety while staying 1:1 deterministic.
        let safeName = SemanticSearchContract.sha256Hex(Data(recordingID.utf8))
        return directory.appendingPathComponent("\(safeName).\(Self.fileExtension)")
    }

    /// Loads the cached index for `recordingID` only if its integrity check passes and its `EmbedKey` matches.
    /// Corrupt or truncated files are immediately discarded so the caller can rebuild.
    public func load(recordingID: String, expectedEmbedKey: String) -> CachedRecordingIndex? {
        let url = fileURL(for: recordingID)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        guard let decoded = decode(data), decoded.recordingID == recordingID else {
            // Corrupt or malformed cache entry: discard immediately.
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        // Never serve a prior generation while rebuilding.
        guard decoded.embedKey == expectedEmbedKey else {
            return nil
        }
        return decoded
    }

    /// Atomically publishes a complete recording index only if `verifyCurrentKey()` still holds.
    /// Returns `true` if published, `false` if skipped because the recording disappeared or its key changed.
    @discardableResult
    public func publish(
        _ index: CachedRecordingIndex,
        verifyCurrentKey: () -> Bool
    ) throws -> Bool {
        guard verifyCurrentKey() else { return false }
        let encoded = try encode(index)
        guard verifyCurrentKey() else { return false }
        try Self.prepareProtectedDirectory(directory)
        let url = fileURL(for: index.recordingID)
        try DurableFile.write(encoded, to: url)
        Self.applyProtectionAndExcludeBackup(to: url)
        return true
    }

    /// Removes the cached index for a deleted/evicted recording.
    public func evict(recordingID: String) {
        try? FileManager.default.removeItem(at: fileURL(for: recordingID))
    }

    /// Removes cached files for recordings not present in `keeping`.
    public func prune(keeping recordingIDs: Set<String>) {
        let keptNames = Set(recordingIDs.map { "\(SemanticSearchContract.sha256Hex(Data($0.utf8))).\(Self.fileExtension)" })
        guard let entries = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return
        }
        for entry in entries where entry.pathExtension == Self.fileExtension || entry.lastPathComponent.hasSuffix(DurableFile.temporarySuffix) {
            if !keptNames.contains(entry.lastPathComponent) {
                try? FileManager.default.removeItem(at: entry)
            }
        }
    }

    // MARK: - Binary Framing & Integrity

    private func encode(_ index: CachedRecordingIndex) throws -> Data {
        let dim = SemanticSearchContract.mrlDimension
        precondition(index.packedVectors.count % dim == 0)
        precondition(index.vectorSlots.count == index.passages.count)
        let vectorCount = index.packedVectors.count / dim
        let meta = MetadataPayload(
            recordingID: index.recordingID,
            embedKey: index.embedKey,
            passages: index.passages,
            vectorSlots: index.vectorSlots,
            vectorCount: vectorCount
        )
        let metaBytes = try JSONEncoder().encode(meta)
        var body = Data()
        body.reserveCapacity(4 + metaBytes.count + index.packedVectors.count)
        var metaLen = UInt32(metaBytes.count).bigEndian
        withUnsafeBytes(of: &metaLen) { body.append(contentsOf: $0) }
        body.append(metaBytes)
        index.packedVectors.withUnsafeBytes { body.append(contentsOf: $0) }

        let digest = SHA256.hash(data: body)
        var framed = Data()
        framed.reserveCapacity(Self.magic.count + 32 + body.count)
        framed.append(contentsOf: Self.magic)
        framed.append(contentsOf: digest)
        framed.append(body)
        return framed
    }

    private func decode(_ data: Data) -> CachedRecordingIndex? {
        let headerSize = Self.magic.count + 32 + 4
        guard data.count >= headerSize else { return nil }
        guard data.prefix(Self.magic.count).elementsEqual(Self.magic) else { return nil }

        let storedDigest = data[Self.magic.count..<(Self.magic.count + 32)]
        let body = data[(Self.magic.count + 32)...]
        let computedDigest = SHA256.hash(data: body)
        guard storedDigest.elementsEqual(computedDigest) else { return nil }

        let lenStart = body.startIndex
        let metaLen = (UInt32(body[lenStart]) << 24)
            | (UInt32(body[lenStart + 1]) << 16)
            | (UInt32(body[lenStart + 2]) << 8)
            | UInt32(body[lenStart + 3])
        let metaStart = lenStart + 4
        let metaEnd = metaStart + Int(metaLen)
        guard metaEnd <= body.endIndex else { return nil }

        guard let meta = try? JSONDecoder().decode(MetadataPayload.self, from: body[metaStart..<metaEnd]) else {
            return nil
        }
        guard meta.vectorSlots.count == meta.passages.count else { return nil }
        let expectedVectorBytes = meta.vectorCount * SemanticSearchContract.mrlDimension
        let vectorSlice = body[metaEnd..<body.endIndex]
        guard vectorSlice.count == expectedVectorBytes else { return nil }

        var vectors = [Int8](repeating: 0, count: expectedVectorBytes)
        if expectedVectorBytes > 0 {
            vectors.withUnsafeMutableBytes { dest in
                _ = vectorSlice.copyBytes(to: dest)
            }
        }
        for slot in meta.vectorSlots {
            if let slot, (slot < 0 || slot >= meta.vectorCount) { return nil }
        }
        return CachedRecordingIndex(
            recordingID: meta.recordingID,
            embedKey: meta.embedKey,
            passages: meta.passages,
            vectorSlots: meta.vectorSlots,
            packedVectors: vectors
        )
    }

    private static func prepareProtectedDirectory(_ dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        applyProtectionAndExcludeBackup(to: dir)
    }

    private static func applyProtectionAndExcludeBackup(to url: URL) {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #endif
    }
}
