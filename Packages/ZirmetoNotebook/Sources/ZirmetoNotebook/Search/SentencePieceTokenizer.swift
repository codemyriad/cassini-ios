import Foundation

/// Pure-Swift SentencePiece BPE tokenizer for `tokenizer.model` (`ModelProto`) used by EmbeddingGemma 2 (`r2`).
///
/// Decodes `pieces` (piece string, BPE merge score, type), `trainer_spec` (unk_id, byte_fallback), and
/// `normalizer_spec` (add_dummy_prefix, remove_extra_whitespaces), then runs exact BPE merging with `<0xXX>` byte
/// fallback and wraps sequences in `BOS=2` / `EOS=1`.
public struct SentencePieceTokenizer: Sendable {
    public enum LoadError: Error, Equatable, Sendable {
        case truncatedProtobuf
        case unsupportedWireType(UInt64)
        case emptyVocabulary
    }

    private enum PieceType: Int {
        case normal = 1
        case unknown = 2
        case control = 3
        case userDefined = 4
        case unused = 5
        case byte = 6
    }

    private struct Piece: Sendable {
        let bytes: [UInt8]
        let score: Float
        let type: PieceType
    }

    private static let metaspaceUTF8: [UInt8] = [0xE2, 0x96, 0x81] // '▁' (U+2581)

    private let pieces: [Piece]
    /// Keyed on exact raw UTF-8 bytes rather than `String` so canonically equivalent Unicode pieces
    /// (e.g. precomposed `▁آ` vs decomposed `▁آ`) retain distinct SentencePiece token IDs.
    private let tokenToID: [[UInt8]: Int64]
    private let byteTokens: [UInt8: Int64]
    private let unkID: Int64
    private let byteFallback: Bool
    private let addDummyPrefix: Bool

    public var vocabularySize: Int { pieces.count }

    /// Loads a SentencePiece `ModelProto` from raw protobuf bytes (`tokenizer.model`).
    public init(modelProtoData data: Data) throws {
        var parsedPieces: [Piece] = []
        var unkID: Int64 = 0
        var byteFallback = true
        var addDummyPrefix = true

        var reader = ProtobufReader(data: data)
        while !reader.isAtEnd {
            let tag = try reader.readVarint()
            let fieldNumber = tag >> 3
            let wireType = tag & 0x7
            switch (fieldNumber, wireType) {
            case (1, 2): // repeated SentencePiece pieces
                let slice = try reader.readLengthDelimited()
                parsedPieces.append(try Self.parsePiece(slice))
            case (2, 2): // optional TrainerSpec trainer_spec
                let slice = try reader.readLengthDelimited()
                let trainer = try Self.parseTrainerSpec(slice)
                if let u = trainer.unkID { unkID = u }
                if let bf = trainer.byteFallback { byteFallback = bf }
            case (3, 2): // optional NormalizerSpec normalizer_spec
                let slice = try reader.readLengthDelimited()
                if let dp = try Self.parseNormalizerSpec(slice) { addDummyPrefix = dp }
            default:
                try reader.skip(wireType: wireType)
            }
        }

        guard !parsedPieces.isEmpty else { throw LoadError.emptyVocabulary }

        var tokenToID: [[UInt8]: Int64] = [:]
        tokenToID.reserveCapacity(parsedPieces.count)
        var byteTokens: [UInt8: Int64] = [:]
        for (idx, piece) in parsedPieces.enumerated() {
            let id = Int64(idx)
            if tokenToID[piece.bytes] == nil {
                tokenToID[piece.bytes] = id
            }
            if piece.type == .byte, let byte = Self.parseByteToken(piece.bytes) {
                byteTokens[byte] = id
            }
        }

        self.pieces = parsedPieces
        self.tokenToID = tokenToID
        self.byteTokens = byteTokens
        self.unkID = unkID
        self.byteFallback = byteFallback
        self.addDummyPrefix = addDummyPrefix
    }

    /// Loads `tokenizer.model` from disk.
    public init(contentsOf url: URL) throws {
        try self.init(modelProtoData: Data(contentsOf: url))
    }

    /// Encodes a prompted passage (`"title: none | text: " + passage`) with `BOS=2` and `EOS=1`.
    public func encodePassage(_ passage: String) -> [Int64] {
        encodeWithSpecialTokens(SemanticSearchContract.passagePrefix + passage)
    }

    /// Encodes a prompted query (`"task: search result | query: " + trimmedQuery`) with `BOS=2` and `EOS=1`.
    /// Returns `nil` if the trimmed query is empty or the complete token sequence exceeds 512 tokens.
    public func encodeQuery(_ query: String) -> [Int64]? {
        let trimmed = SemanticSearchContract.trimASCIIWhitespace(query)
        guard !trimmed.isEmpty else { return nil }
        let ids = encodeWithSpecialTokens(SemanticSearchContract.queryPrefix + trimmed)
        guard ids.count <= SemanticSearchContract.maxInputTokens else { return nil }
        return ids
    }

    /// Complete token count for a passage (including BOS, `title: none | text: ` prefix, passage text, and EOS).
    public func passageTokenCount(_ passage: String) -> Int {
        encodePassage(passage).count
    }

    /// Encodes raw text wrapped in `BOS=2` and `EOS=1`.
    public func encodeWithSpecialTokens(_ text: String) -> [Int64] {
        var ids: [Int64] = [SemanticSearchContract.bosTokenID]
        ids.append(contentsOf: encode(text))
        ids.append(SemanticSearchContract.eosTokenID)
        return ids
    }

    /// Encodes raw text into token IDs (without BOS/EOS) using SentencePiece BPE.
    public func encode(_ text: String) -> [Int64] {
        guard !text.isEmpty else { return [] }
        // Split into initial Unicode scalar UTF-8 symbols (not grapheme clusters) so combining marks
        // participate in BPE merges identically to SentencePiece C++.
        var symbols = normalizeToScalarSymbols(text)
        guard !symbols.isEmpty else { return [] }
        var prev = Array(-1..<(symbols.count - 1))
        var next = Array(1..<symbols.count) + [-1]
        var alive = [Bool](repeating: true, count: symbols.count)

        struct Candidate: Comparable {
            let score: Float
            let left: Int
            let right: Int
            let merged: [UInt8]

            static func < (lhs: Candidate, rhs: Candidate) -> Bool {
                if lhs.score != rhs.score { return lhs.score < rhs.score }
                // Higher index has lower priority on ties (leftmost merge wins).
                return lhs.left > rhs.left
            }
        }

        var heap = MaxHeap<Candidate>()
        func maybePush(_ left: Int, _ right: Int) {
            guard left >= 0, right >= 0, alive[left], alive[right] else { return }
            let merged = symbols[left] + symbols[right]
            guard let id = tokenToID[merged] else { return }
            let piece = pieces[Int(id)]
            guard piece.type == .normal || piece.type == .userDefined else { return }
            heap.push(Candidate(score: piece.score, left: left, right: right, merged: merged))
        }

        for i in 0..<(symbols.count - 1) {
            maybePush(i, i + 1)
        }

        while let best = heap.pop() {
            let l = best.left
            let r = best.right
            guard alive[l], alive[r], next[l] == r else { continue }
            guard symbols[l] + symbols[r] == best.merged else { continue }
            symbols[l] = best.merged
            alive[r] = false
            let afterR = next[r]
            next[l] = afterR
            if afterR >= 0 { prev[afterR] = l }
            maybePush(prev[l], l)
            maybePush(l, next[l])
        }

        var output: [Int64] = []
        output.reserveCapacity(symbols.count)
        var cursor = 0
        while cursor >= 0 && cursor < symbols.count {
            if alive[cursor] {
                let sym = symbols[cursor]
                if let id = tokenToID[sym] {
                    output.append(id)
                } else if byteFallback && !byteTokens.isEmpty {
                    for byte in sym {
                        output.append(byteTokens[byte] ?? unkID)
                    }
                } else {
                    output.append(unkID)
                }
            }
            cursor = next[cursor]
        }
        return output
    }

    private func normalizeToScalarSymbols(_ text: String) -> [[UInt8]] {
        // SentencePiece replaces ASCII space ' ' (0x20) with metaspace '▁' (U+2581) and optionally prepends '▁',
        // operating on individual Unicode scalars rather than extended grapheme clusters.
        var symbols: [[UInt8]] = []
        symbols.reserveCapacity(text.unicodeScalars.count + (addDummyPrefix ? 1 : 0))
        if addDummyPrefix {
            symbols.append(Self.metaspaceUTF8)
        }
        for scalar in text.unicodeScalars {
            if scalar == " " {
                symbols.append(Self.metaspaceUTF8)
            } else {
                symbols.append(Array(scalar.utf8))
            }
        }
        return symbols
    }

    private static func parseByteToken(_ bytes: [UInt8]) -> UInt8? {
        guard bytes.count == 6,
              bytes[0] == 0x3C, // '<'
              bytes[1] == 0x30, // '0'
              bytes[2] == 0x78, // 'x'
              bytes[5] == 0x3E, // '>'
              let hi = hexNibble(bytes[3]),
              let lo = hexNibble(bytes[4])
        else { return nil }
        return (hi << 4) | lo
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30       // '0'...'9'
        case 0x41...0x46: return byte - 0x41 + 10  // 'A'...'F'
        case 0x61...0x66: return byte - 0x61 + 10  // 'a'...'f'
        default: return nil
        }
    }

    // MARK: - Minimal Protobuf Wire Reader

    private static func parsePiece(_ data: Data) throws -> Piece {
        var reader = ProtobufReader(data: data)
        var pieceBytes: [UInt8] = []
        var score: Float = 0
        var type = PieceType.normal
        while !reader.isAtEnd {
            let tag = try reader.readVarint()
            let field = tag >> 3
            let wire = tag & 0x7
            switch (field, wire) {
            case (1, 2):
                let bytes = try reader.readLengthDelimited()
                pieceBytes = Array(bytes)
            case (2, 5):
                score = try reader.readFloat32()
            case (3, 0):
                let raw = Int(try reader.readVarint())
                type = PieceType(rawValue: raw) ?? .normal
            default:
                try reader.skip(wireType: wire)
            }
        }
        return Piece(bytes: pieceBytes, score: score, type: type)
    }

    private static func parseTrainerSpec(_ data: Data) throws -> (unkID: Int64?, byteFallback: Bool?) {
        var reader = ProtobufReader(data: data)
        var unkID: Int64?
        var byteFallback: Bool?
        while !reader.isAtEnd {
            let tag = try reader.readVarint()
            let field = tag >> 3
            let wire = tag & 0x7
            switch (field, wire) {
            case (35, 0): // byte_fallback
                byteFallback = try reader.readVarint() != 0
            case (40, 0): // unk_id
                unkID = Int64(bitPattern: try reader.readVarint())
            default:
                try reader.skip(wireType: wire)
            }
        }
        return (unkID, byteFallback)
    }

    private static func parseNormalizerSpec(_ data: Data) throws -> Bool? {
        var reader = ProtobufReader(data: data)
        var addDummyPrefix: Bool?
        while !reader.isAtEnd {
            let tag = try reader.readVarint()
            let field = tag >> 3
            let wire = tag & 0x7
            switch (field, wire) {
            case (3, 0): // add_dummy_prefix
                addDummyPrefix = try reader.readVarint() != 0
            default:
                try reader.skip(wireType: wire)
            }
        }
        return addDummyPrefix
    }

    private struct ProtobufReader {
        let data: Data
        var index: Data.Index

        init(data: Data) {
            self.data = data
            self.index = data.startIndex
        }

        var isAtEnd: Bool { index >= data.endIndex }

        mutating func readVarint() throws -> UInt64 {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while index < data.endIndex {
                let byte = data[index]
                index = data.index(after: index)
                result |= UInt64(byte & 0x7F) << shift
                if byte & 0x80 == 0 { return result }
                shift += 7
                if shift >= 64 { throw LoadError.truncatedProtobuf }
            }
            throw LoadError.truncatedProtobuf
        }

        mutating func readFloat32() throws -> Float {
            guard data.distance(from: index, to: data.endIndex) >= 4 else { throw LoadError.truncatedProtobuf }
            var bits: UInt32 = 0
            for i in 0..<4 {
                bits |= UInt32(data[index]) << (8 * i)
                index = data.index(after: index)
            }
            return Float(bitPattern: bits)
        }

        mutating func readLengthDelimited() throws -> Data {
            let length = Int(try readVarint())
            guard length >= 0, data.distance(from: index, to: data.endIndex) >= length else {
                throw LoadError.truncatedProtobuf
            }
            let end = data.index(index, offsetBy: length)
            let slice = data[index..<end]
            index = end
            return slice
        }

        mutating func skip(wireType: UInt64) throws {
            switch wireType {
            case 0:
                _ = try readVarint()
            case 1:
                guard data.distance(from: index, to: data.endIndex) >= 8 else { throw LoadError.truncatedProtobuf }
                index = data.index(index, offsetBy: 8)
            case 2:
                _ = try readLengthDelimited()
            case 5:
                guard data.distance(from: index, to: data.endIndex) >= 4 else { throw LoadError.truncatedProtobuf }
                index = data.index(index, offsetBy: 4)
            default:
                throw LoadError.unsupportedWireType(wireType)
            }
        }
    }

    private struct MaxHeap<Element: Comparable> {
        private var storage: [Element] = []

        mutating func push(_ element: Element) {
            storage.append(element)
            siftUp(storage.count - 1)
        }

        mutating func pop() -> Element? {
            guard !storage.isEmpty else { return nil }
            if storage.count == 1 { return storage.removeLast() }
            let top = storage[0]
            storage[0] = storage.removeLast()
            siftDown(0)
            return top
        }

        private mutating func siftUp(_ start: Int) {
            var child = start
            while child > 0 {
                let parent = (child - 1) / 2
                if storage[parent] < storage[child] {
                    storage.swapAt(parent, child)
                    child = parent
                } else {
                    break
                }
            }
        }

        private mutating func siftDown(_ start: Int) {
            var parent = start
            let count = storage.count
            while true {
                let left = parent * 2 + 1
                let right = left + 1
                var largest = parent
                if left < count && storage[largest] < storage[left] { largest = left }
                if right < count && storage[largest] < storage[right] { largest = right }
                if largest == parent { break }
                storage.swapAt(parent, largest)
                parent = largest
            }
        }
    }
}
