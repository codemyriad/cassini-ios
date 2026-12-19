import CryptoKit
import Foundation

/// Persisted on-device meeting summary and provenance (D123, `meeting.schema.json`).
/// Committed atomically inside `note.json` only after verification succeeds; stale summaries whose
/// `transcriptDigest` no longer matches the current transcript are ignored for display until regenerated.
public struct NoteSummary: Codable, Hashable, Sendable {
    public static let defaultPromptVersion = "strict-v3-act"

    public var markdown: String
    public var modelId: String
    public var promptVersion: String
    /// Completion instant in UTC floored to whole seconds (`YYYY-MM-DDTHH:mm:ssZ`).
    public var generatedAtUtc: String
    /// Lowercase 64-char hex SHA-256 of the UTF-8 bytes of the complete model input transcript
    /// (resolved speaker labels, excluding hidden background speech, LF line endings, no BOM).
    public var transcriptDigest: String

    public init(
        markdown: String,
        modelId: String,
        promptVersion: String = NoteSummary.defaultPromptVersion,
        generatedAtUtc: String,
        transcriptDigest: String
    ) {
        self.markdown = markdown
        self.modelId = modelId
        self.promptVersion = promptVersion
        self.generatedAtUtc = generatedAtUtc
        self.transcriptDigest = transcriptDigest
    }

    /// Formats `date` as UTC floored to whole seconds (`YYYY-MM-DDTHH:mm:ssZ`), matching `meeting.schema.json`.
    public static func formatUtc(_ date: Date) -> String {
        let floored = Date(timeIntervalSince1970: floor(date.timeIntervalSince1970))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: floored)
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02dZ",
            c.year ?? 1970, c.month ?? 1, c.day ?? 1,
            c.hour ?? 0, c.minute ?? 0, c.second ?? 0
        )
    }

    /// Builds the canonical model-input transcript text for `note`: resolved speaker labels, excluding
    /// hidden background speakers, joined with LF (`\n`), with no BOM, trimming, or Unicode normalization.
    public static func modelInputTranscript(for note: Note) -> String {
        let speakers = Dictionary(
            (note.speakers ?? []).map { ($0.byteID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var lines: [String] = []
        lines.reserveCapacity(note.transcript.count)
        for segment in note.transcript {
            let speaker = segment.speakerID.flatMap { speakers[Data($0.utf8)] }
            if speaker?.background == true { continue }
            let words = segment.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !words.isEmpty else { continue }
            lines.append(speaker.map { "\($0.name): \(words)" } ?? words)
        }
        return lines.joined(separator: "\n")
    }

    /// Lowercase 64-char hex SHA-256 of the UTF-8 bytes of `text`.
    public static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Lowercase 64-char hex SHA-256 of `modelInputTranscript(for: note)`.
    public static func transcriptDigest(for note: Note) -> String {
        sha256Hex(modelInputTranscript(for: note))
    }

    /// Whether all five required schema fields are structurally valid.
    public var isValidSchema: Bool {
        !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !modelId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !promptVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && generatedAtUtc.count == 20
            && generatedAtUtc.hasSuffix("Z")
            && transcriptDigest.count == 64
            && transcriptDigest.unicodeScalars.allSatisfy {
                ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f")
            }
    }

    /// Whether this summary is valid and matches `note`'s current transcript digest.
    public func isCurrent(for note: Note) -> Bool {
        isValidSchema && transcriptDigest == Self.transcriptDigest(for: note)
    }
}

extension Note {
    /// Returns the persisted summary only when it is valid and matches the note's current transcript digest (D123).
    public var currentSummary: NoteSummary? {
        guard let summary, summary.isCurrent(for: self) else { return nil }
        return summary
    }

    /// Commits a verified summary only when the note is not trashed and its transcript digest still matches
    /// `expectedDigest` (D123 stale-result protection). Returns true if committed.
    @discardableResult
    public mutating func applySummary(_ candidate: NoteSummary, expectedDigest: String) -> Bool {
        guard trashedAt == nil,
              candidate.isValidSchema,
              candidate.transcriptDigest == expectedDigest,
              NoteSummary.transcriptDigest(for: self) == expectedDigest
        else { return false }
        summary = candidate
        return true
    }
}
