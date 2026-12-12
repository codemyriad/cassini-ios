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

    @Test func canonicalEquivalentTokensRetainDistinctIDsAndCombiningMarksSplitByScalar() throws {
        // Mirrors the pinned EmbeddingGemma 2 SentencePiece vocabulary where canonically equivalent
        // pieces (e.g. ▁آ = U+0622 vs ▁آ = U+0627 U+0653) have distinct token IDs and BPE operates
        // on Unicode scalars rather than extended grapheme clusters.
        let pieces: [(String, Float, Int)] = [
            ("<pad>", 0, 3),                 // 0
            ("<eos>", 0, 3),                 // 1
            ("<bos>", 0, 3),                 // 2
            ("<unk>", 0, 2),                 // 3
            ("\u{2581}", -100, 1),           // 4
            ("\u{0622}", -100, 1),           // 5: precomposed آ
            ("\u{0627}", -100, 1),           // 6: base ا
            ("\u{0653}", -100, 1),           // 7: combining madda ٓ
            ("\u{2581}\u{0622}", -2998, 1),  // 8: ▁آ (precomposed, matches pinned ID 3492)
            ("\u{2581}\u{0627}", -5000, 1),  // 9: ▁ا (intermediate BPE merge)
            ("\u{2581}\u{0627}\u{0653}", -19078, 1), // 10: ▁آ (decomposed, matches pinned ID 19572)
            ("c", -100, 1),                  // 11
            ("a", -100, 1),                  // 12
            ("f", -100, 1),                  // 13
            ("e", -100, 1),                  // 14
            ("\u{00E9}", -100, 1),           // 15: precomposed é
            ("\u{0301}", -100, 1),           // 16: combining acute ́
            ("\u{2581}c", -50, 1),           // 17
            ("\u{2581}ca", -40, 1),          // 18
            ("\u{2581}caf", -30, 1),         // 19
            ("\u{2581}cafe", -20, 1),        // 20: matches pinned ID 24364
            ("\u{2581}caf\u{00E9}", -10, 1), // 21: matches pinned ID 33443
        ]

        let tokenizer = try SentencePieceTokenizer(
            modelProtoData: Self.makeModelProto(pieces: pieces, addDummyPrefix: false)
        )

        // Exact UTF-8 keys keep canonically equivalent pieces distinct.
        #expect(tokenizer.encode(" \u{0622}") == [8])
        #expect(tokenizer.encode(" \u{0627}\u{0653}") == [10])

        // Scalar-based initial symbols allow "▁caf" + "e" -> "▁cafe" before trailing combining acute.
        #expect(tokenizer.encode(" caf\u{00E9}") == [21])
        #expect(tokenizer.encode(" cafe\u{0301}") == [20, 16])

        // Space followed by a combining mark still escapes the ASCII space to metaspace '▁'.
        #expect(tokenizer.encode(" \u{0301}") == [4, 16])
    }

    @Test func pinnedEmbeddingGemma2TokenizerMatchesGoldenTokenIDsWhenPresent() throws {
        guard let url = Self.locatePinnedTokenizer() else { return }
        let tokenizer = try SentencePieceTokenizer(contentsOf: url)
        #expect(tokenizer.vocabularySize == 262_144)

        // Canonically equivalent Arabic tokens must preserve their distinct pinned IDs (3492 vs 19572).
        #expect(tokenizer.encode(" \u{0622}") == [3492])
        #expect(tokenizer.encode(" \u{0627}\u{0653}") == [19572])

        // Precomposed vs decomposed accented Latin must split by scalar so "▁cafe" merges before combining acute.
        #expect(tokenizer.encode(" caf\u{00E9}") == [33443])
        #expect(tokenizer.encode(" cafe\u{0301}") == [24364, 238288])

        // Prompted passage and query golden token IDs (BOS=2 ... EOS=1).
        #expect(tokenizer.encodePassage("hello world") == [2, 3250, 236787, 7293, 1109, 1816, 236787, 29104, 1902, 1])
        #expect(tokenizer.encodeQuery("budget review") == [2, 8071, 236787, 3927, 1354, 1109, 7609, 236787, 7715, 3540, 1])
    }

    private static func locatePinnedTokenizer() -> URL? {
        if let env = ProcessInfo.processInfo.environment["CASSINI_EMBEDDING_TOKENIZER"], !env.isEmpty {
            let url = URL(fileURLWithPath: env)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Search
            .deletingLastPathComponent() // CassiniNotebookTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // CassiniNotebook
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // repo root
        let rel = "models/embeddinggemma-2-text-int8/89cef0454bc6e723f9f7fc53df0e2c881ba672fd00d8678c02d677f0b1ebee2c/tokenizer.model"
        for base in [".tools/ci-models", ".tools/models"] {
            let candidate = repoRoot.appendingPathComponent(base).appendingPathComponent(rel)
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }
}
