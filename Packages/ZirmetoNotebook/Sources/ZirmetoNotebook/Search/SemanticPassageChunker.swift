import Foundation

/// One flat `cassini.words.v1` item in file order (`contract/SEMANTIC-SEARCH.md`).
public struct SemanticWordItem: Hashable, Sendable, Codable {
    public var speaker: String
    public var startMs: Int64
    public var endMs: Int64
    public var text: String

    public init(speaker: String, startMs: Int64, endMs: Int64, text: String) {
        self.speaker = speaker
        self.startMs = startMs
        self.endMs = endMs
        self.text = text
    }
}

/// One `turn-1` single-speaker passage extracted from a recording's flat `items[]` array.
public struct SemanticPassage: Hashable, Sendable, Codable {
    public var recordingID: String
    public var ordinal: Int
    public var speakerID: String
    public var turnIDs: [Int]
    public var positions: [Int]
    public var text: String
    public var startMs: Int64
    public var endMs: Int64
    public var denseEligible: Bool

    public init(
        recordingID: String,
        ordinal: Int,
        speakerID: String,
        turnIDs: [Int],
        positions: [Int],
        text: String,
        startMs: Int64,
        endMs: Int64,
        denseEligible: Bool
    ) {
        self.recordingID = recordingID
        self.ordinal = ordinal
        self.speakerID = speakerID
        self.turnIDs = turnIDs
        self.positions = positions
        self.text = text
        self.startMs = startMs
        self.endMs = endMs
        self.denseEligible = denseEligible
    }
}

/// Deterministic `turn-1` passage extraction (`contract/SEMANTIC-SEARCH.md`).
public enum SemanticPassageChunker {
    private struct RetainedWord {
        let text: String
        let startMs: Int64
        let endMs: Int64
        let index: Int
        let turnID: Int
    }

    private static let sentenceEndings: Set<Character> = [".", "!", "?", "。", "！", "？"]

    /// Extract `turn-1` passages from `items` in file order.
    /// `tokenCount` returns the complete prompted sequence token count (including BOS, prefix, text, and EOS).
    public static func chunk(
        recordingID: String = "",
        items: [SemanticWordItem]?,
        tokenCount: (String) -> Int
    ) -> [SemanticPassage] {
        guard let items, !items.isEmpty else { return [] }

        var passages: [SemanticPassage] = []
        var nextOrdinal = 0

        func fits(_ words: ArraySlice<RetainedWord>) -> Bool {
            guard words.count <= SemanticSearchContract.maxWordsPerPassage else { return false }
            let joined = words.map(\.text).joined(separator: " ")
            return tokenCount(joined) <= SemanticSearchContract.maxInputTokens
        }

        func emit(speaker: String, words: ArraySlice<RetainedWord>) {
            guard let first = words.first else { return }
            var turns: [Int] = []
            var seenTurns: Set<Int> = []
            var positions: [Int] = []
            positions.reserveCapacity(words.count)
            var minStart = first.startMs
            var maxEnd = first.endMs
            var text = ""
            for word in words {
                if seenTurns.insert(word.turnID).inserted { turns.append(word.turnID) }
                positions.append(word.index)
                if word.startMs < minStart { minStart = word.startMs }
                if word.endMs > maxEnd { maxEnd = word.endMs }
                if !text.isEmpty { text.append(" ") }
                text.append(word.text)
            }
            let eligible = words.count <= SemanticSearchContract.maxWordsPerPassage
                && tokenCount(text) <= SemanticSearchContract.maxInputTokens
            passages.append(SemanticPassage(
                recordingID: recordingID,
                ordinal: nextOrdinal,
                speakerID: speaker,
                turnIDs: turns,
                positions: positions,
                text: text,
                startMs: minStart,
                endMs: maxEnd,
                denseEligible: eligible
            ))
            nextOrdinal += 1
        }

        func partition(speaker: String, words: [RetainedWord]) {
            guard !words.isEmpty else { return }
            var first = 0
            while first < words.count {
                var stop = first
                var boundary: Int?
                while stop < words.count && fits(words[first...stop]) {
                    stop += 1
                    if stop < words.count {
                        let endsSentence = words[stop - 1].text.last.map { sentenceEndings.contains($0) } == true
                        let hasPause = words[stop].startMs - words[stop - 1].endMs >= SemanticSearchContract.pauseSplitMs
                        if endsSentence || hasPause {
                            boundary = stop
                        }
                    }
                }
                let cut: Int
                if stop == words.count {
                    cut = words.count
                } else if let boundary {
                    cut = boundary
                } else {
                    cut = max(stop, first + 1)
                }
                emit(speaker: speaker, words: words[first..<cut])
                first = cut
            }
        }

        var index = 0
        while index < items.count {
            let runSpeaker = items[index].speaker
            let runSpeakerBytes = Data(runSpeaker.utf8)
            let turnID = index
            var group: [RetainedWord] = []
            var maxEnd: Int64?

            while index < items.count && Data(items[index].speaker.utf8) == runSpeakerBytes {
                let item = items[index]
                let trimmed = SemanticSearchContract.trimASCIIWhitespace(item.text)
                if !trimmed.isEmpty {
                    if let currentMaxEnd = maxEnd, item.startMs - currentMaxEnd > SemanticSearchContract.pauseSplitMs {
                        partition(speaker: runSpeaker, words: group)
                        group.removeAll(keepingCapacity: true)
                        maxEnd = nil
                    }
                    group.append(RetainedWord(
                        text: trimmed,
                        startMs: item.startMs,
                        endMs: item.endMs,
                        index: index,
                        turnID: turnID
                    ))
                    maxEnd = maxEnd.map { max($0, item.endMs) } ?? item.endMs
                }
                index += 1
            }
            partition(speaker: runSpeaker, words: group)
        }

        return passages
    }

    /// Async variant of `chunk` using exact async token counts for every candidate prefix and emitted passage.
    /// Propagates errors (such as `CancellationError`) from `tokenCount` so callers can abort promptly.
    public static func chunk(
        recordingID: String = "",
        items: [SemanticWordItem]?,
        isolation: isolated (any Actor)? = #isolation,
        tokenCount: (String) async throws -> Int
    ) async throws -> [SemanticPassage] {
        guard let items, !items.isEmpty else { return [] }

        var passages: [SemanticPassage] = []
        var nextOrdinal = 0

        func fits(_ words: ArraySlice<RetainedWord>) async throws -> Bool {
            guard words.count <= SemanticSearchContract.maxWordsPerPassage else { return false }
            let joined = words.map(\.text).joined(separator: " ")
            return try await tokenCount(joined) <= SemanticSearchContract.maxInputTokens
        }

        func emit(speaker: String, words: ArraySlice<RetainedWord>) async throws {
            guard let first = words.first else { return }
            var turns: [Int] = []
            var seenTurns: Set<Int> = []
            var positions: [Int] = []
            positions.reserveCapacity(words.count)
            var minStart = first.startMs
            var maxEnd = first.endMs
            var text = ""
            for word in words {
                if seenTurns.insert(word.turnID).inserted { turns.append(word.turnID) }
                positions.append(word.index)
                if word.startMs < minStart { minStart = word.startMs }
                if word.endMs > maxEnd { maxEnd = word.endMs }
                if !text.isEmpty { text.append(" ") }
                text.append(word.text)
            }
            let eligible: Bool
            if words.count <= SemanticSearchContract.maxWordsPerPassage {
                eligible = try await tokenCount(text) <= SemanticSearchContract.maxInputTokens
            } else {
                eligible = false
            }
            passages.append(SemanticPassage(
                recordingID: recordingID,
                ordinal: nextOrdinal,
                speakerID: speaker,
                turnIDs: turns,
                positions: positions,
                text: text,
                startMs: minStart,
                endMs: maxEnd,
                denseEligible: eligible
            ))
            nextOrdinal += 1
        }

        func partition(speaker: String, words: [RetainedWord]) async throws {
            guard !words.isEmpty else { return }
            var first = 0
            while first < words.count {
                var stop = first
                var boundary: Int?
                while stop < words.count {
                    guard try await fits(words[first...stop]) else { break }
                    stop += 1
                    if stop < words.count {
                        let endsSentence = words[stop - 1].text.last.map { sentenceEndings.contains($0) } == true
                        let hasPause = words[stop].startMs - words[stop - 1].endMs >= SemanticSearchContract.pauseSplitMs
                        if endsSentence || hasPause {
                            boundary = stop
                        }
                    }
                }
                let cut: Int
                if stop == words.count {
                    cut = words.count
                } else if let boundary {
                    cut = boundary
                } else {
                    cut = max(stop, first + 1)
                }
                try await emit(speaker: speaker, words: words[first..<cut])
                first = cut
            }
        }

        var index = 0
        while index < items.count {
            let runSpeaker = items[index].speaker
            let runSpeakerBytes = Data(runSpeaker.utf8)
            let turnID = index
            var group: [RetainedWord] = []
            var maxEnd: Int64?

            while index < items.count && Data(items[index].speaker.utf8) == runSpeakerBytes {
                let item = items[index]
                let trimmed = SemanticSearchContract.trimASCIIWhitespace(item.text)
                if !trimmed.isEmpty {
                    if let currentMaxEnd = maxEnd, item.startMs - currentMaxEnd > SemanticSearchContract.pauseSplitMs {
                        try await partition(speaker: runSpeaker, words: group)
                        group.removeAll(keepingCapacity: true)
                        maxEnd = nil
                    }
                    group.append(RetainedWord(
                        text: trimmed,
                        startMs: item.startMs,
                        endMs: item.endMs,
                        index: index,
                        turnID: turnID
                    ))
                    maxEnd = maxEnd.map { max($0, item.endMs) } ?? item.endMs
                }
                index += 1
            }
            try await partition(speaker: runSpeaker, words: group)
        }

        return passages
    }

    /// Reads spoken words from a `Note` in canonical file order without synthetic `(Name:` chip labels (BUG-CLASSES #9).
    public static func wordItems(from note: Note) -> [SemanticWordItem] {
        var items: [SemanticWordItem] = []
        for segment in note.transcript {
            let speaker = segment.speakerID ?? segment.speaker ?? ""
            if !segment.words.isEmpty {
                for word in segment.words {
                    items.append(SemanticWordItem(
                        speaker: speaker,
                        startMs: Int64((word.start * 1000).rounded()),
                        endMs: Int64((word.end * 1000).rounded()),
                        text: word.text
                    ))
                }
            } else {
                let startMs = Int64((segment.start * 1000).rounded())
                let endMs = Int64((segment.end * 1000).rounded())
                for token in segment.text.split(whereSeparator: \.isWhitespace) {
                    items.append(SemanticWordItem(
                        speaker: speaker,
                        startMs: startMs,
                        endMs: endMs,
                        text: String(token)
                    ))
                }
            }
        }
        return items
    }
}
