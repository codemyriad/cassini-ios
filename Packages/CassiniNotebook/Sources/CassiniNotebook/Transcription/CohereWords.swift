import CassiniCore
import Foundation

/// One raw word reported by `transcribe.cpp` (`transcribe_get_word`), with 10 ms precision timestamps relative to
/// the start of the decoded PCM buffer (head padding included).
public struct CohereRawWord: Codable, Hashable, Sendable {
    public var text: String
    public var startMs: Int64
    public var endMs: Int64

    public init(text: String, startMs: Int64, endMs: Int64) {
        self.text = text
        self.startMs = startMs
        self.endMs = endMs
    }
}

/// One raw decode result from `transcribe.cpp`: the full transcript text, per-word timestamps, and whether
/// `transcribe_run` reported a partial-result status (`TRANSCRIBE_ERR_OUTPUT_TRUNCATED` = 18 or
/// `TRANSCRIBE_ERR_OUTPUT_REPETITION` = 19).
public struct CohereRecognizedWords: Codable, Hashable, Sendable {
    public var text: String
    public var words: [CohereRawWord]
    public var partial: Bool

    public init(text: String, words: [CohereRawWord], partial: Bool = false) {
        self.text = text
        self.words = words
        self.partial = partial
    }
}

/// Pure rules for Cohere Transcribe 2 Nano word timestamps, punctuation and language codes.
public enum CohereWords {
    /// The 14 ISO 639-1 language codes supported by Cohere Transcribe 2 Nano (contract/MODELS.md).
    public static let supportedLanguages: Set<String> = [
        "ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh",
    ]

    /// Normalizes a BCP-47 tag (such as `"en-US"` or `"pt_BR"`) to a supported 2-letter code, or `nil` when empty
    /// or unsupported (letting the model auto-detect).
    public static func normalizedLanguage(_ tag: String?) -> String? {
        guard let tag else { return nil }
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let primary = trimmed.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map { String($0).lowercased() } ?? ""
        return supportedLanguages.contains(primary) ? primary : nil
    }

    /// Converts `transcribe.cpp` word entries into `DecodedWord`s in a single linear pass.
    /// - Preserves punctuation attached to words and ignores whitespace-only entries.
    /// - Rejects non-blank text with no timed words (`JobFailure.timings`).
    /// - Rejects negative or inverted timestamps (`startMs < 0 || endMs < startMs`) with `JobFailure.timings`.
    public static func decodedWords(_ result: CohereRecognizedWords) throws(JobFailure) -> [DecodedWord] {
        var out: [DecodedWord] = []
        out.reserveCapacity(result.words.count)
        for entry in result.words {
            let trimmed = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard entry.startMs >= 0, entry.endMs >= entry.startMs else { throw .timings }
            let word = Word("", entry.startMs, entry.endMs, trimmed)
            out.append(DecodedWord(word, capMs: entry.endMs))
        }
        if out.isEmpty && !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw .timings
        }
        return out
    }
}
