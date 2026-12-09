import CassiniCore
import CryptoKit
import Foundation
import Synchronization

/// Offline final-text language label (`docs/cohere-final.md` §5, exact port of GNOME `cohere_language.py`).
///
/// This is NOT a generic fastText deserializer: only the exact hash-pinned `lid.176.ftz` weights are accepted.
/// No OS locale, optional host executable, or ASR language hint enters the prediction.
/// A missing or corrupt asset degrades cleanly to `"und"` and never discards transcribed words.
public enum CohereLanguage {
    public static let pinnedModelSHA256 = "8f3472cfe8738a7b6099e8e999c3cbfae0dcd15696aac7d7738a8039db603e83"
    public static let blockSize = 32
    public static let minimumRemainder = 4
    public static let maxTokenScalars = 128
    public static let confidenceThreshold = 0.8

    public enum LoadError: Error, Equatable, Sendable {
        case missingAsset
        case hashMismatch
        case malformedAsset
    }

    /// Signed-byte 32-bit FNV-1a hash matching fastText / `cohere_language._hash`.
    static func fnvHash(_ data: [UInt8]) -> UInt32 {
        var value: UInt32 = 2166136261
        for byte in data {
            let signed = UInt32(bitPattern: Int32(Int8(bitPattern: byte)))
            value = (value ^ signed) &* 16777619
        }
        return value
    }

    /// Hash-pinned `lid.176.ftz` classifier. Immutable and thread-safe after construction.
    public final class Classifier: Sendable {
        private let vocab: [Data: Int]
        private let buckets: [Int32: Int]
        private let labels: [String]
        private let dim: Int
        private let embeddings: [Float]
        private let output: [Float]
        private let tree: [(Int, Int)]

        public init(data blob: Data) throws {
            let digest = SHA256.hash(data: blob).map { String(format: "%02x", $0) }.joined()
            guard digest == CohereLanguage.pinnedModelSHA256 else {
                throw LoadError.hashMismatch
            }
            guard blob.count >= 92 else { throw LoadError.malformedAsset }

            let size = Int(Self.readInt32(blob, at: 64))
            let nwords = Int(Self.readInt32(blob, at: 68))
            let nlabels = Int(Self.readInt32(blob, at: 72))
            let prune = Int(Self.readInt64(blob, at: 84))
            guard size > 0, nwords >= 0, nlabels > 0, prune >= 0, size >= nwords + nlabels else {
                throw LoadError.malformedAsset
            }

            var off = 92
            var vocab: [Data: Int] = [:]
            vocab.reserveCapacity(nwords)
            var labels: [String] = []
            labels.reserveCapacity(nlabels)
            var counts: [Int64] = []
            counts.reserveCapacity(nlabels * 2)

            for i in 0..<size {
                guard let end = blob[off...].firstIndex(of: 0), end + 10 <= blob.count else {
                    throw LoadError.malformedAsset
                }
                let token = blob[off..<end]
                let count = Self.readInt64(blob, at: end + 1)
                off = end + 10
                if i < nwords {
                    vocab[Data(token)] = i
                } else {
                    guard let rawLabel = String(data: token, encoding: .ascii) else {
                        throw LoadError.malformedAsset
                    }
                    let stripped = rawLabel.hasPrefix("__label__") ? String(rawLabel.dropFirst(9)) : rawLabel
                    labels.append(stripped)
                    counts.append(count)
                }
            }

            guard off + 8 * prune + 22 <= blob.count else { throw LoadError.malformedAsset }
            var buckets: [Int32: Int] = [:]
            buckets.reserveCapacity(prune)
            for _ in 0..<prune {
                let a = Self.readInt32(blob, at: off)
                let b = Int(Self.readInt32(blob, at: off + 4))
                buckets[a] = nwords + b
                off += 8
            }

            // Quantized input header: <BBqqi (22 bytes)
            let rows = Int(Self.readInt64(blob, at: off + 2))
            let dim = Int(Self.readInt64(blob, at: off + 10))
            let nbytes = Int(Self.readInt32(blob, at: off + 18))
            off += 22
            guard rows > 0, dim == 16, nbytes == rows * 8 else { throw LoadError.malformedAsset }

            let codesOffset = off
            off += nbytes + 16
            let centroidsOffset = off
            let centroidsCount = dim * 256
            off += centroidsCount * 4
            let normsOffset = off
            off += rows + 16
            let scaleOffset = off
            off += 256 * 4 + 1 + 16
            let outputOffset = off
            let outputCount = nlabels * dim
            guard outputOffset + outputCount * 4 <= blob.count else { throw LoadError.malformedAsset }

            var centroids = [Float](repeating: 0, count: centroidsCount)
            for i in 0..<centroidsCount {
                centroids[i] = Self.readFloat32(blob, at: centroidsOffset + i * 4)
            }
            var scaleTable = [Float](repeating: 0, count: 256)
            for i in 0..<256 {
                scaleTable[i] = Self.readFloat32(blob, at: scaleOffset + i * 4)
            }

            // Dequantize PQ rows into float32 embeddings, matching NumPy centroids[arange(8), codes] * scale[:, None].
            var embeddings = [Float](repeating: 0, count: rows * dim)
            for row in 0..<rows {
                let scale = scaleTable[Int(blob[normsOffset + row])]
                let codeBase = codesOffset + row * 8
                let embBase = row * dim
                for j in 0..<8 {
                    let code = Int(blob[codeBase + j])
                    let cBase = (j * 256 + code) * 2
                    embeddings[embBase + j * 2] = centroids[cBase] * scale
                    embeddings[embBase + j * 2 + 1] = centroids[cBase + 1] * scale
                }
            }

            var output = [Float](repeating: 0, count: outputCount)
            for i in 0..<outputCount {
                output[i] = Self.readFloat32(blob, at: outputOffset + i * 4)
            }

            var tree: [(Int, Int)] = []
            tree.reserveCapacity(max(0, nlabels - 1))
            var leaf = nlabels - 1
            var node = nlabels
            for _ in 0..<(nlabels - 1) {
                let left: Int
                if leaf >= 0 && (node >= counts.count || counts[leaf] < counts[node]) {
                    left = leaf
                    leaf -= 1
                } else {
                    left = node
                    node += 1
                }
                let right: Int
                if leaf >= 0 && (node >= counts.count || counts[leaf] < counts[node]) {
                    right = leaf
                    leaf -= 1
                } else {
                    right = node
                    node += 1
                }
                tree.append((left, right))
                counts.append(counts[left] + counts[right])
            }

            self.vocab = vocab
            self.buckets = buckets
            self.labels = labels
            self.dim = dim
            self.embeddings = embeddings
            self.output = output
            self.tree = tree
        }

        public convenience init(url: URL) throws {
            let data: Data
            do {
                data = try Data(contentsOf: url, options: .mappedIfSafe)
            } catch {
                throw LoadError.missingAsset
            }
            try self.init(data: data)
        }

        private func features(for token: String, into ids: inout [Int]) {
            let utf8 = Data(token.utf8)
            if let wordID = vocab[utf8] {
                ids.append(wordID)
            }
            if token == "</s>" { return }
            let marked = Array(("<" + token + ">").unicodeScalars)
            let total = marked.count
            for i in 0..<total {
                let maxN = min(total - i, 4)
                guard maxN >= 2 else { continue }
                for n in 2...maxN {
                    var ngramBytes: [UInt8] = []
                    ngramBytes.reserveCapacity(n * 4)
                    for scalar in marked[i..<(i + n)] {
                        for b in scalar.utf8 {
                            ngramBytes.append(b)
                        }
                    }
                    let bucket = Int32(CohereLanguage.fnvHash(ngramBytes) % 2_000_000)
                    if let idx = buckets[bucket] {
                        ids.append(idx)
                    }
                }
            }
        }

        /// Predicts the language label for one token block, or `nil` when below the 0.8 posterior threshold.
        public func label(_ words: [String]) -> String? {
            var ids: [Int] = []
            ids.reserveCapacity(words.count * 8 + 1)
            for w in words {
                features(for: w, into: &ids)
            }
            features(for: "</s>", into: &ids)
            guard !ids.isEmpty else { return nil }

            // Binary64 mean of dequantized float32 embeddings.
            var hidden = [Double](repeating: 0, count: dim)
            for idx in ids {
                let base = idx * dim
                for d in 0..<dim {
                    hidden[d] += Double(embeddings[base + d])
                }
            }
            let invCount = 1.0 / Double(ids.count)
            for d in 0..<dim {
                hidden[d] *= invCount
            }

            let n = labels.count
            var node = 2 * n - 2
            var probability = 1.0
            while node >= n {
                let rowIdx = node - n
                let rowBase = rowIdx * dim
                var logit = 0.0
                for d in 0..<dim {
                    logit += Double(output[rowBase + d]) * hidden[d]
                }
                probability /= 1.0 + exp(-abs(logit))
                if probability < CohereLanguage.confidenceThreshold {
                    return nil
                }
                let pair = tree[rowIdx]
                node = logit >= 0 ? pair.1 : pair.0
            }
            return labels[node]
        }

        private static func readInt32(_ data: Data, at offset: Int) -> Int32 {
            let b0 = UInt32(data[offset])
            let b1 = UInt32(data[offset + 1]) << 8
            let b2 = UInt32(data[offset + 2]) << 16
            let b3 = UInt32(data[offset + 3]) << 24
            return Int32(bitPattern: b0 | b1 | b2 | b3)
        }

        private static func readInt64(_ data: Data, at offset: Int) -> Int64 {
            var value: UInt64 = 0
            for i in 0..<8 {
                value |= UInt64(data[offset + i]) << (UInt64(i) * 8)
            }
            return Int64(bitPattern: value)
        }

        private static func readFloat32(_ data: Data, at offset: Int) -> Float {
            let b0 = UInt32(data[offset])
            let b1 = UInt32(data[offset + 1]) << 8
            let b2 = UInt32(data[offset + 2]) << 16
            let b3 = UInt32(data[offset + 3]) << 24
            return Float(bitPattern: b0 | b1 | b2 | b3)
        }
    }

    private static let cachedClassifier = Mutex<(loaded: Bool, classifier: Classifier?)>((false, nil))

    /// Loads and caches the bundled `lid.176.ftz` classifier, returning `nil` if missing or corrupt.
    public static func defaultClassifier() -> Classifier? {
        cachedClassifier.withLock { state in
            if state.loaded { return state.classifier }
            state.loaded = true
            guard let url = Bundle.module.url(forResource: "lid.176", withExtension: "ftz") else {
                state.classifier = nil
                return nil
            }
            state.classifier = try? Classifier(url: url)
            return state.classifier
        }
    }

    /// Independent per-track 32-token evidence accumulator (`cohere_language.Evidence`).
    /// Track interleaving order does not affect the result.
    public struct Evidence: Sendable {
        private let classifierProvider: @Sendable () -> Classifier?
        private var pending: [Int: [String]] = [:]
        private var labels: Set<String> = []

        public init(classifier: @escaping @Sendable () -> Classifier? = CohereLanguage.defaultClassifier) {
            self.classifierProvider = classifier
        }

        private mutating func vote(_ block: [String]) {
            guard block.count >= CohereLanguage.minimumRemainder, labels.count < 2 else { return }
            if let model = classifierProvider(), let code = model.label(block) {
                labels.insert(code)
            }
        }

        public mutating func add(track: Int, words: [Word]) {
            add(track: track, texts: words.map(\.text))
        }

        public mutating func add(track: Int, texts: [String]) {
            guard labels.count < 2 else { return }
            var block = pending[track] ?? []
            for token in CohereLanguage.tokenize(texts) {
                block.append(token)
                if block.count == CohereLanguage.blockSize {
                    vote(block)
                    block.removeAll(keepingCapacity: true)
                }
            }
            pending[track] = block
        }

        public mutating func finish() -> String {
            for (_, block) in pending {
                vote(block)
            }
            return labels.count == 1 ? labels.first! : "und"
        }
    }

    /// Filters and splits emitted word texts into valid `lid.176.ftz` tokens (`TRANSCRIPTION-PARITY.md` §4.2).
    public static func tokenize(_ wordTexts: [String]) -> [String] {
        var tokens: [String] = []
        tokens.reserveCapacity(wordTexts.count)
        for text in wordTexts {
            for rawToken in text.split(whereSeparator: \.isWhitespace) {
                let token = String(rawToken)
                if token.unicodeScalars.count > maxTokenScalars
                    || token.hasPrefix("__label__")
                    || token == "</s>" {
                    continue
                }
                tokens.append(token)
            }
        }
        return tokens
    }

    /// Groups tokens into disjoint 32-token blocks plus a final remainder block iff its length is `>= 4`.
    public static func blocks(from tokens: [String]) -> [[String]] {
        var result: [[String]] = []
        var offset = 0
        while offset < tokens.count {
            let end = min(tokens.count, offset + blockSize)
            let count = end - offset
            if count == blockSize || count >= minimumRemainder {
                result.append(Array(tokens[offset..<end]))
            }
            offset = end
        }
        return result
    }

    /// Aggregates per-track block predictions under the asset integrity and `>= 0.8` unanimity rules.
    public static func aggregate(
        assetAvailable: Bool,
        assetSha256: String,
        trackBlockPredictions: [[(label: String, probability: Double)]]
    ) -> String {
        guard assetAvailable, assetSha256 == pinnedModelSHA256 else { return "und" }
        var confident: Set<String> = []
        for track in trackBlockPredictions {
            for pred in track where pred.probability >= confidenceThreshold {
                confident.insert(pred.label)
                if confident.count > 1 { return "und" }
            }
        }
        return confident.count == 1 ? confident.first! : "und"
    }
}
