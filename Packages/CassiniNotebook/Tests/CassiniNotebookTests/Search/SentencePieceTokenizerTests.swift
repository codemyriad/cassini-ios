import Foundation
import Testing
@testable import CassiniNotebook

@Suite struct SentencePieceTokenizerTests {
    /// Builds a minimal valid SentencePiece `ModelProto` protobuf binary for deterministic unit testing.
    private static func makeModelProto(pieces: [(String, Float, Int)], addDummyPrefix: Bool = true, byteFallback: Bool = true) -> Data {
        var out = Data()

        func appendVarint(_ value: UInt64, to data: inout Data) {
            var v = value
            while true {
                var byte = UInt8(v & 0x7F)
                v >>= 7
                if v != 0 { byte |= 0x80 }
                data.append(byte)
                if v == 0 { break }
            }
        }

        func appendLengthDelimited(field: UInt64, payload: Data, to data: inout Data) {
            appendVarint((field << 3) | 2, to: &data)
            appendVarint(UInt64(payload.count), to: &data)
            data.append(payload)
        }

        for (text, score, type) in pieces {
            var pieceData = Data()
            appendLengthDelimited(field: 1, payload: Data(text.utf8), to: &pieceData)
            appendVarint((2 << 3) | 5, to: &pieceData)
            var bits = score.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { pieceData.append(contentsOf: $0) }
            appendVarint((3 << 3) | 0, to: &pieceData)
            appendVarint(UInt64(type), to: &pieceData)
            appendLengthDelimited(field: 1, payload: pieceData, to: &out)
        }

        // TrainerSpec (field 2): byte_fallback (35), unk_id (40 = 3)
        var trainer = Data()
        appendVarint((35 << 3) | 0, to: &trainer)
        appendVarint(byteFallback ? 1 : 0, to: &trainer)
        appendVarint((40 << 3) | 0, to: &trainer)
        appendVarint(3, to: &trainer)
        appendLengthDelimited(field: 2, payload: trainer, to: &out)

        // NormalizerSpec (field 3): add_dummy_prefix (3)
        var norm = Data()
        appendVarint((3 << 3) | 0, to: &norm)
        appendVarint(addDummyPrefix ? 1 : 0, to: &norm)
        appendLengthDelimited(field: 3, payload: norm, to: &out)

        return out
    }

    @Test func bpeMergesByteFallbackAndPromptEncoding() throws {
        var pieces: [(String, Float, Int)] = [
            ("<pad>", 0, 3),     // 0
            ("<eos>", 0, 3),     // 1
            ("<bos>", 0, 3),     // 2
            ("<unk>", 0, 2),     // 3
            ("\u{2581}", -10, 1), // 4
            ("h", -10, 1),       // 5
            ("e", -10, 1),       // 6
            ("l", -10, 1),       // 7
            ("o", -10, 1),       // 8
            ("he", -2, 1),       // 9
            ("ll", -3, 1),       // 10
            ("llo", -1, 1),      // 11
            ("hello", 0, 1),     // 12
            ("\u{2581}hello", 1, 1), // 13
        ]
        // Add byte fallback tokens for UTF-8 bytes of "!" (0x21)
        pieces.append(("<0x21>", 0, 6)) // 14

        let tokenizer = try SentencePieceTokenizer(modelProtoData: Self.makeModelProto(pieces: pieces))
        #expect(tokenizer.vocabularySize == 15)

        // "hello" -> ▁hello (merged via highest score)
        #expect(tokenizer.encode("hello") == [13])

        // "hello!" -> ▁hello + byte fallback <0x21>
        #expect(tokenizer.encode("hello!") == [13, 14])

        // BOS=2 and EOS=1 wrapping
        let wrapped = tokenizer.encodeWithSpecialTokens("hello")
        #expect(wrapped == [2, 13, 1])

        // Over-budget query (>512 tokens) returns nil so search falls back to lexical-only.
        let hugeQuery = String(repeating: "!", count: 520)
        #expect(tokenizer.encodeQuery(hugeQuery) == nil)
        #expect(tokenizer.encodeQuery("   \t\n ") == nil)
    }
}
