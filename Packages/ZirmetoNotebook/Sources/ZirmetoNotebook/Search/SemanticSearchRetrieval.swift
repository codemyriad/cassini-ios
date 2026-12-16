import Foundation

/// Optional speaker filter targeting a current resolved speaker in one recording (`contract/SEMANTIC-SEARCH.md`).
public struct SemanticSpeakerFilter: Hashable, Sendable, Codable {
    public var recordingID: String
    public var id: String

    public init(recordingID: String, id: String) {
        self.recordingID = recordingID
        self.id = id
    }
}

/// Filters applied to `search_passages(...)` before ranking either lexical or dense lists.
public struct SemanticSearchFilters: Hashable, Sendable, Codable {
    public var speaker: SemanticSpeakerFilter?
    /// Inclusive lower ISO calendar date bound (`YYYY-MM-DD`).
    public var dateFrom: String?
    /// Inclusive upper ISO calendar date bound (`YYYY-MM-DD`).
    public var dateTo: String?
    public var recordingID: String?

    public init(
        speaker: SemanticSpeakerFilter? = nil,
        dateFrom: String? = nil,
        dateTo: String? = nil,
        recordingID: String? = nil
    ) {
        self.speaker = speaker
        self.dateFrom = dateFrom
        self.dateTo = dateTo
        self.recordingID = recordingID
    }
}

/// Current meeting speaker metadata evaluated fresh on every query (D24 merges + R7.4 background).
public struct SemanticMeetingMetadata: Hashable, Sendable {
    public struct Speaker: Hashable, Sendable {
        public var id: String
        public var background: Bool

        public init(id: String, background: Bool = false) {
            self.id = id
            self.background = background
        }
    }

    public struct Merge: Hashable, Sendable {
        public var from: String
        public var into: String

        public init(from: String, into: String) {
            self.from = from
            self.into = into
        }
    }

    public var speakers: [Speaker]
    public var speakerMerges: [Merge]

    public init(speakers: [Speaker], speakerMerges: [Merge] = []) {
        self.speakers = speakers
        self.speakerMerges = speakerMerges
    }

    /// Replays D24 ordered `speakerMerges`, flattening chains and ignoring unknown or cyclic entries.
    /// Keyed by exact UTF-8 byte identity.
    public func resolvedSpeakers() -> [Data: String] {
        var parents: [Data: Data] = [:]
        var canonicalString: [Data: String] = [:]
        for speaker in speakers {
            let key = Data(speaker.id.utf8)
            parents[key] = key
            canonicalString[key] = speaker.id
        }

        func resolve(_ id: Data) -> Data {
            var current = id
            while let parent = parents[current], parent != current {
                if let grandParent = parents[parent] {
                    parents[current] = grandParent
                }
                current = parents[current] ?? parent
            }
            return current
        }

        for merge in speakerMerges {
            let source = Data(merge.from.utf8)
            let target = Data(merge.into.utf8)
            if parents[source] != nil, parents[target] != nil, source == resolve(source) {
                parents[source] = resolve(target)
            }
        }

        var result: [Data: String] = [:]
        result.reserveCapacity(parents.count)
        for key in parents.keys {
            let root = resolve(key)
            if let str = canonicalString[root] {
                result[key] = str
            }
        }
        return result
    }

    /// Exact UTF-8 byte IDs of speakers marked `background: true`.
    public func backgroundSpeakerBytes() -> Set<Data> {
        Set(speakers.filter(\.background).map { Data($0.id.utf8) })
    }

    /// Builds current meeting metadata from a `Note` (reading its selected version's speaker merges if present).
    public static func from(_ note: Note) -> SemanticMeetingMetadata {
        let speakers = (note.speakers ?? []).map { Speaker(id: $0.id, background: $0.background) }
        var merges: [Merge] = []
        if let selected = note.selectedVersionID,
           let version = note.versions?.first(where: { $0.id == selected }),
           let map = version.speakerMerges {
            for key in map.keys.sorted(by: SemanticSearchContract.utf8LessThan) {
                if let target = map[key] {
                    merges.append(Merge(from: key, into: target))
                }
            }
        }
        return SemanticMeetingMetadata(speakers: speakers, speakerMerges: merges)
    }
}

/// One candidate passage entering Hybrid RRF fusion.
public struct SemanticSearchCandidate: Hashable, Sendable {
    public var recordingID: String
    public var ordinal: Int
    public var speakerID: String
    /// Local ISO calendar date (`YYYY-MM-DD`) of the recording, or `nil` if unknown.
    public var date: String?
    /// Relevance score from local lexical matcher (higher ranks first), or `nil` if absent from lexical hits.
    public var lexicalScore: Double?
    /// Cosine similarity score from 256d int8 dense search (higher ranks first, may be negative), or `nil` if absent.
    public var denseScore: Double?
    /// Current recording visibility (false for trashed/hidden recordings).
    public var visible: Bool

    public init(
        recordingID: String,
        ordinal: Int,
        speakerID: String,
        date: String?,
        lexicalScore: Double?,
        denseScore: Double?,
        visible: Bool
    ) {
        self.recordingID = recordingID
        self.ordinal = ordinal
        self.speakerID = speakerID
        self.date = date
        self.lexicalScore = lexicalScore
        self.denseScore = denseScore
        self.visible = visible
    }
}

/// One fused passage result returned by `SemanticSearchRetrieval.searchPassages(...)`.
public struct SemanticPassageHit: Hashable, Sendable {
    public var recordingID: String
    public var ordinal: Int
    public var score: RRFScore
    public var lexicalRank: Int?
    public var denseRank: Int?

    public init(
        recordingID: String,
        ordinal: Int,
        score: RRFScore,
        lexicalRank: Int? = nil,
        denseRank: Int? = nil
    ) {
        self.recordingID = recordingID
        self.ordinal = ordinal
        self.score = score
        self.lexicalRank = lexicalRank
        self.denseRank = denseRank
    }
}

/// D119 Hybrid lexical + dense RRF retrieval engine (`contract/SEMANTIC-SEARCH.md`).
public enum SemanticSearchRetrieval {
    private struct PassageIdentity: Hashable {
        let recordingID: String
        let ordinal: Int
    }

    /// Executes `search_passages(query, speaker?, date_from?, date_to?, recording_id?)` with exact rational RRF (`k=60`).
    public static func searchPassages(
        query: String,
        rows: [SemanticSearchCandidate],
        filters: SemanticSearchFilters = SemanticSearchFilters(),
        meetings: [String: SemanticMeetingMetadata],
        limit: Int? = nil
    ) -> [SemanticPassageHit] {
        guard !SemanticSearchContract.trimASCIIWhitespace(query).isEmpty else { return [] }
        if let from = filters.dateFrom, let to = filters.dateTo,
           SemanticSearchContract.utf8LessThan(to, from) {
            return []
        }

        // Precompute resolved speakers and background sets per recording once for this query.
        var resolvedByRecording: [String: [Data: String]] = [:]
        var backgroundByRecording: [String: Set<Data>] = [:]
        resolvedByRecording.reserveCapacity(meetings.count)
        backgroundByRecording.reserveCapacity(meetings.count)
        for (rid, metadata) in meetings {
            resolvedByRecording[rid] = metadata.resolvedSpeakers()
            backgroundByRecording[rid] = metadata.backgroundSpeakerBytes()
        }

        let speakerFilterBytes = filters.speaker.map { Data($0.id.utf8) }

        // Intersect all supplied filters and exclude invisible recordings & background speakers BEFORE ranking.
        let candidates = rows.filter { row in
            guard row.visible else { return false }
            let rid = row.recordingID
            let sourceBytes = Data(row.speakerID.utf8)
            let resolvedID = resolvedByRecording[rid]?[sourceBytes] ?? row.speakerID
            let resolvedBytes = Data(resolvedID.utf8)
            if backgroundByRecording[rid]?.contains(resolvedBytes) == true {
                return false
            }
            if let speakerFilter = filters.speaker {
                guard rid == speakerFilter.recordingID, resolvedBytes == speakerFilterBytes else { return false }
            }
            if let recFilter = filters.recordingID {
                guard rid == recFilter else { return false }
            }
            if let dateFrom = filters.dateFrom {
                guard let date = row.date, !SemanticSearchContract.utf8LessThan(date, dateFrom) else { return false }
            }
            if let dateTo = filters.dateTo {
                guard let date = row.date, !SemanticSearchContract.utf8LessThan(dateTo, date) else { return false }
            }
            return true
        }

        let lexicalRanked = candidates
            .filter { $0.lexicalScore != nil }
            .sorted { lhs, rhs in
                let ls = lhs.lexicalScore!, rs = rhs.lexicalScore!
                if ls != rs { return ls > rs }
                return identityLessThan(lhs.recordingID, lhs.ordinal, rhs.recordingID, rhs.ordinal)
            }

        let denseRanked = candidates
            .filter { $0.denseScore != nil }
            .sorted { lhs, rhs in
                let ls = lhs.denseScore!, rs = rhs.denseScore!
                if ls != rs { return ls > rs }
                return identityLessThan(lhs.recordingID, lhs.ordinal, rhs.recordingID, rhs.ordinal)
            }

        var scores: [PassageIdentity: RRFScore] = [:]
        var lexicalRanks: [PassageIdentity: Int] = [:]
        var denseRanks: [PassageIdentity: Int] = [:]

        for (index, row) in lexicalRanked.enumerated() {
            let rank = index + 1
            let id = PassageIdentity(recordingID: row.recordingID, ordinal: row.ordinal)
            scores[id] = (scores[id] ?? .zero) + RRFScore.reciprocal(rank: rank)
            lexicalRanks[id] = rank
        }
        for (index, row) in denseRanked.enumerated() {
            let rank = index + 1
            let id = PassageIdentity(recordingID: row.recordingID, ordinal: row.ordinal)
            scores[id] = (scores[id] ?? .zero) + RRFScore.reciprocal(rank: rank)
            denseRanks[id] = rank
        }

        var hits = scores.map { id, score in
            SemanticPassageHit(
                recordingID: id.recordingID,
                ordinal: id.ordinal,
                score: score,
                lexicalRank: lexicalRanks[id],
                denseRank: denseRanks[id]
            )
        }
        hits.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return identityLessThan(lhs.recordingID, lhs.ordinal, rhs.recordingID, rhs.ordinal)
        }

        if let limit, limit >= 0, hits.count > limit {
            return Array(hits.prefix(limit))
        }
        return hits
    }

    private static func identityLessThan(_ lhsRec: String, _ lhsOrd: Int, _ rhsRec: String, _ rhsOrd: Int) -> Bool {
        if lhsRec != rhsRec { return SemanticSearchContract.utf8LessThan(lhsRec, rhsRec) }
        return lhsOrd < rhsOrd
    }
}

/// Adapts iOS's local `SearchQuery`/`SearchText` matcher to rank distinct passages lexically (D119).
public enum PassageLexicalScorer {
    /// Scores `passageText` against `query`. Returns `nil` if any query phrase is absent; otherwise a deterministic
    /// positive relevance score (higher for more matches and tighter passage length).
    public static func score(passageText: String, query: SearchQuery) -> Double? {
        let searchText = SearchText(passageText)
        return score(searchText: searchText, query: query)
    }

    public static func score(searchText: SearchText, query: SearchQuery) -> Double? {
        var totalMatches = 0
        for phrase in query.folded {
            let count = searchText.matchCount(of: phrase)
            guard count > 0 else { return nil }
            totalMatches += count
        }
        let length = max(1, searchText.tokenCount)
        // BM25-inspired saturation: more phrase hits rank higher; shorter passages with the same hits rank higher.
        let tf = Double(totalMatches)
        let k1 = 1.2
        let b = 0.75
        let avgLen = 40.0
        return (tf * (k1 + 1.0)) / (tf + k1 * (1.0 - b + b * (Double(length) / avgLen)))
    }

    /// Builds a highlighted snippet around matched query phrases in `passageText`.
    public static func snippet(for passageText: String, query: SearchQuery, tokens: Int = 15) -> String {
        SearchText(passageText).snippet(query.folded, tokens: tokens)
    }
}
