import Foundation
import Testing
@testable import CassiniNotebook

/// Offline conformance suite for `vectors/semantic-search/cases.json` (`contract/SEMANTIC-SEARCH.md`, D119).
@Suite struct SemanticSearchVectorTests {
    private struct UpstreamPin: Decodable {
        let repository: String
        let commit: String
        let path: String
        let files: [String: String]
    }

    private struct CasesFile: Decodable {
        struct ChunkCase: Decodable {
            struct Expected: Decodable, Equatable {
                let speaker: String
                let turns: [Int]
                let positions: [Int]
                let text: String
                let start: Int64
                let end: Int64
                let dense: Bool
            }
            let name: String
            let prefixCost: Int
            let wordCosts: [String: Int]
            let items: [SemanticWordItem]?
            let expected: [Expected]
        }

        struct VectorCase: Decodable {
            let input: [String: Double]
            let codes: [String: Int]?
        }

        struct CosineCase: Decodable {
            let a: [[Int]]
            let b: [[Int]]
            let score: Double
        }

        struct RowCase: Decodable {
            let recording_id: String
            let ordinal: Int
            let speaker: String
            let date: String?
            let lexical: Double?
            let dense: Double?
            let visible: Bool
        }

        struct QueryCase: Decodable {
            struct Filters: Decodable {
                struct Speaker: Decodable {
                    let recording_id: String
                    let id: String
                }
                let speaker: Speaker?
                let recording_id: String?
                let date_from: String?
                let date_to: String?
            }
            let query: String
            let snapshot: String?
            let filters: Filters
            let expected: [[JSONScalar]]
        }

        struct KeyCase: Decodable {
            let fields: [String]
            let digest: String
        }

        struct MeetingCase: Decodable {
            struct Speaker: Decodable {
                let id: String
                let background: Bool?
            }
            struct Merge: Decodable {
                let from: String
                let into: String
            }
            let speakers: [Speaker]
            let speakerMerges: [Merge]?
        }

        let chunking: [ChunkCase]
        let vectors: [VectorCase]
        let cosines: [CosineCase]
        let rows: [RowCase]
        let queries: [QueryCase]
        let keys: [KeyCase]
        let meetings: [String: [String: MeetingCase]]
    }

    private enum JSONScalar: Decodable, Equatable {
        case string(String)
        case int(Int)

        init(from decoder: any Decoder) throws {
            let single = try decoder.singleValueContainer()
            if let i = try? single.decode(Int.self) {
                self = .int(i)
            } else {
                self = .string(try single.decode(String.self))
            }
        }
    }

    private func loadCases() throws -> CasesFile {
        let url = try #require(
            Bundle.module.url(forResource: "cases", withExtension: "json", subdirectory: "semantic-search"),
            "Vendored semantic-search/cases.json missing"
        )
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(CasesFile.self, from: data)
    }

    @Test func vendoredVectorPinMatchesSHA256() throws {
        let upstreamURL = try #require(
            Bundle.module.url(forResource: "UPSTREAM", withExtension: "json", subdirectory: "semantic-search")
        )
        let casesURL = try #require(
            Bundle.module.url(forResource: "cases", withExtension: "json", subdirectory: "semantic-search")
        )
        let pin = try JSONDecoder().decode(UpstreamPin.self, from: Data(contentsOf: upstreamURL))
        let digest = SemanticSearchContract.sha256Hex(try Data(contentsOf: casesURL))
        #expect(pin.repository == "codemyriad/cassini-ux")
        #expect(pin.files["cases.json"] == digest)
    }

    @Test func chunkingConformanceVectors() throws {
        let data = try loadCases()
        #expect(!data.chunking.isEmpty)
        for c in data.chunking {
            let actual = SemanticPassageChunker.chunk(items: c.items) { text in
                let words = text.split(separator: " ")
                let wordSum = words.reduce(0) { $0 + (c.wordCosts[String($1)] ?? 1) }
                return 2 + c.prefixCost + wordSum
            }
            let mapped = actual.map {
                CasesFile.ChunkCase.Expected(
                    speaker: $0.speakerID,
                    turns: $0.turnIDs,
                    positions: $0.positions,
                    text: $0.text,
                    start: $0.startMs,
                    end: $0.endMs,
                    dense: $0.denseEligible
                )
            }
            #expect(mapped == c.expected, "Chunking mismatch for case: \(c.name)")
            #expect(actual.map(\.ordinal) == Array(0..<actual.count))
        }
    }

    @Test func vectorQuantizationConformanceVectors() throws {
        let data = try loadCases()
        #expect(!data.vectors.isEmpty)
        for c in data.vectors {
            var row = [Double](repeating: 0, count: SemanticSearchContract.fullDimension)
            for (indexStr, value) in c.input {
                let idx = try #require(Int(indexStr))
                row[idx] = value
            }
            let codes = SemanticVectorMath.quantize(row)
            if let expected = c.codes {
                let actualCodes = try #require(codes)
                #expect(actualCodes.count == SemanticSearchContract.mrlDimension)
                var sparse: [String: Int] = [:]
                for (i, v) in actualCodes.enumerated() where v != 0 {
                    sparse[String(i)] = Int(v)
                }
                #expect(sparse == expected)
            } else {
                #expect(codes == nil)
            }
        }
        // Reject nonfinite and wrong-length outputs.
        var nanRow = [Float](repeating: 1, count: 768)
        nanRow[400] = .nan
        #expect(SemanticVectorMath.quantize(nanRow) == nil)
        var infRow = [Float](repeating: 1, count: 768)
        infRow[10] = .infinity
        #expect(SemanticVectorMath.quantize(infRow) == nil)
        #expect(SemanticVectorMath.quantize([Float](repeating: 1, count: 256)) == nil)
    }

    @Test func cosineConformanceVectors() throws {
        let data = try loadCases()
        #expect(!data.cosines.isEmpty)

        func expand(_ runs: [[Int]]) -> [Int8] {
            var result: [Int8] = []
            result.reserveCapacity(256)
            for run in runs {
                let val = Int8(run[0])
                let count = run[1]
                result.append(contentsOf: repeatElement(val, count: count))
            }
            return result
        }

        for c in data.cosines {
            let a = expand(c.a)
            let b = expand(c.b)
            #expect(a.count == 256 && b.count == 256)
            let score = SemanticVectorMath.cosine(a, b)
            #expect(abs(score - c.score) <= 1e-12, "Expected \(c.score), got \(score)")
        }
    }

    @Test func retrievalAndHybridRRFConformanceVectors() throws {
        let data = try loadCases()
        #expect(!data.queries.isEmpty)

        let rows = data.rows.map {
            SemanticSearchCandidate(
                recordingID: $0.recording_id,
                ordinal: $0.ordinal,
                speakerID: $0.speaker,
                date: $0.date,
                lexicalScore: $0.lexical,
                denseScore: $0.dense,
                visible: $0.visible
            )
        }

        for q in data.queries {
            let snapshotName = q.snapshot ?? "current"
            let rawMeetings = try #require(data.meetings[snapshotName])
            let meetings: [String: SemanticMeetingMetadata] = rawMeetings.mapValues { m in
                SemanticMeetingMetadata(
                    speakers: m.speakers.map { .init(id: $0.id, background: $0.background == true) },
                    speakerMerges: (m.speakerMerges ?? []).map { .init(from: $0.from, into: $0.into) }
                )
            }
            let filters = SemanticSearchFilters(
                speaker: q.filters.speaker.map { .init(recordingID: $0.recording_id, id: $0.id) },
                dateFrom: q.filters.date_from,
                dateTo: q.filters.date_to,
                recordingID: q.filters.recording_id
            )
            let hits = SemanticSearchRetrieval.searchPassages(
                query: q.query,
                rows: rows,
                filters: filters,
                meetings: meetings
            )
            let actual: [[JSONScalar]] = hits.map {
                [.string($0.recordingID), .int($0.ordinal), .string($0.score.description)]
            }
            #expect(actual == q.expected, "Query mismatch for '\(q.query)' snapshot '\(snapshotName)'")
        }
    }

    @Test func embedKeyConformanceVectors() throws {
        let data = try loadCases()
        #expect(!data.keys.isEmpty)
        for c in data.keys {
            #expect(SemanticSearchContract.embedKey(fields: c.fields) == c.digest)
        }
    }

    @Test func wordItemsFromNoteExcludeSyntheticChipLabelsAndKeepCanonicalOrder() {
        var note = Note(title: "Sync", createdAt: Date(timeIntervalSince1970: 1))
        note.status = .ready
        note.speakers = [NoteSpeaker(id: "ada", name: "Ada"), NoteSpeaker(id: "ben", name: "Ben")]
        note.transcript = [
            TranscriptSegment(
                text: "We ship tomorrow",
                start: 0,
                end: 2,
                speaker: "Ada",
                speakerID: "ada",
                words: [
                    TimedWord(text: "We", start: 0.0, end: 0.5),
                    TimedWord(text: "ship", start: 0.5, end: 1.0),
                    TimedWord(text: "tomorrow", start: 1.0, end: 2.0),
                ]
            ),
            TranscriptSegment(
                text: "Sounds great",
                start: 1.5,
                end: 2.2,
                speaker: "Ben",
                speakerID: "ben",
                words: [
                    TimedWord(text: "Sounds", start: 1.5, end: 1.8),
                    TimedWord(text: "great", start: 1.8, end: 2.2),
                ]
            ),
        ]
        let items = SemanticPassageChunker.wordItems(from: note)
        let passages = SemanticPassageChunker.chunk(recordingID: note.id.uuidString, items: items) {
            2 + 8 + $0.split(separator: " ").count
        }
        #expect(passages.count == 2)
        #expect(passages[0].speakerID == "ada")
        #expect(passages[0].text == "We ship tomorrow")
        #expect(!passages[0].text.contains("Ben:"))
        #expect(passages[1].speakerID == "ben")
        #expect(passages[1].text == "Sounds great")
        #expect(passages[1].turnIDs == [3])
        #expect(passages[1].positions == [3, 4])
    }

    @Test func chunkingAndScoringScaleLinearlyOnElevenHourTranscript() throws {
        // BUG-CLASSES #1 & #17: 11-hour transcript (~100k words), bounded by thread CPU scaling (2N vs N), never wall clock.
        func makeItems(count: Int) -> [SemanticWordItem] {
            var items: [SemanticWordItem] = []
            items.reserveCapacity(count)
            for i in 0..<count {
                let speaker = (i / 45) % 2 == 0 ? "spk_1" : "spk_2"
                let start = Int64(i) * 400
                let text = (i % 15 == 14) ? "word\(i % 500)." : "word\(i % 500)"
                items.append(SemanticWordItem(speaker: speaker, startMs: start, endMs: start + 300, text: text))
            }
            return items
        }

        let smallItems = makeItems(count: 50_000)
        let largeItems = makeItems(count: 100_000)

        let small = try measureThreadCPU {
            SemanticPassageChunker.chunk(recordingID: "rec", items: smallItems) {
                2 + 8 + $0.split(separator: " ").count
            }
        }
        let large = try measureThreadCPU {
            SemanticPassageChunker.chunk(recordingID: "rec", items: largeItems) {
                2 + 8 + $0.split(separator: " ").count
            }
        }
        #expect(large.value.count >= small.value.count * 2 - 2)
        let smallNs = Double(small.elapsed.components.seconds) * 1e9 + Double(small.elapsed.components.attoseconds) * 1e-9
        let largeNs = Double(large.elapsed.components.seconds) * 1e9 + Double(large.elapsed.components.attoseconds) * 1e-9
        // Near-linear scaling: 2N must stay well below 4x N (quadratic would be >= 4x).
        #expect(largeNs < max(smallNs * 3.5, 50_000_000), "Chunking scaled super-linearly: N=\(smallNs)ns, 2N=\(largeNs)ns")
    }
}
