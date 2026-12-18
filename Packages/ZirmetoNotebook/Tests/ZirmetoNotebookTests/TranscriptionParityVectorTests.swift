import ZirmetoCore
import ZirmetoNotebook
import ZirmetoWhistle
import CryptoKit
import Foundation
import Synchronization
import Testing

/// Verifies every vendored Wave 0 cross-app transcription parity vector (`codemyriad/cassini-ux`,
/// `vectors/transcription-parity/`, `D-1353` / `D-1356`) against production iOS rules:
/// - `SHA256SUMS` integrity check across all vendored files
/// - `vad-and-silence-vectors.json` (Stage 2.3 `WhistleSpeechGate`; D56 silent-track exclusion is an open delta in `docs/differences.md`)
/// - `whistle-policy-vectors.json` (Stage 3a/4 placement, clamping, presence & ownership via `CohereFinal.placeWords` / `FrameMask`; production Whistle segment-end clamp is also tested end-to-end in `HeadStartPrecomputeTests`)
/// - `parakeet-policy-vectors.json` (Stage 3b D16 token assembly & `SeamMerge.merge` overlap dedup; phone 28 s `SeamMerge.splice` delta documented in `docs/differences.md`)
/// - `cohere-policy-vectors.json` (Stage 3c canonical `cohere-vad-final-v1` profile selection & unchanged VAD spans, D120)
/// - `formatting-and-language-vectors.json` (Stage 5 `lid.176.ftz`, Stage 6 D47 quotes & turn grouping)
@Suite struct TranscriptionParityVectorTests {
    private static func parityRoot() throws -> URL {
        let url = try #require(
            Bundle.module.url(forResource: "SHA256SUMS", withExtension: nil, subdirectory: "transcription-parity"),
            "Missing vendored transcription-parity/SHA256SUMS"
        )
        return url.deletingLastPathComponent()
    }

    private static func loadJSON(_ filename: String) throws -> [String: Any] {
        let data = try Data(contentsOf: try parityRoot().appendingPathComponent(filename))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - SHA256SUMS integrity

    @Test func sha256SumsMatchEveryVendoredVectorFile() throws {
        let root = try Self.parityRoot()
        let sums = try String(contentsOf: root.appendingPathComponent("SHA256SUMS"), encoding: .utf8)
        let lines = sums.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty }
        #expect(lines.count == 5)
        for line in lines {
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            #expect(parts.count == 2)
            let expected = String(parts[0])
            let relPath = String(parts[1]).trimmingCharacters(in: .whitespaces)
            let data = try Data(contentsOf: root.appendingPathComponent(relPath))
            #expect(Self.sha256Hex(data) == expected, "SHA256SUMS mismatch for \(relPath)")
        }
    }

    // MARK: - Stage 1.4 & 2.3: vad-and-silence-vectors.json

    @Test func speechGateVectorsMatchWhistleSpeechGate() throws {
        let root = try Self.loadJSON("vad-and-silence-vectors.json")
        #expect(root["schema"] as? String == "cassini.transcription-parity.vad-and-silence.v1")
        let cases = try #require(root["speechGateCases"] as? [[String: Any]])
        #expect(cases.count == 6)

        for entry in cases {
            let id = try #require(entry["id"] as? String)
            let tailSamples = try #require(entry["tailSamples"] as? Int)
            let probRuns = try #require(entry["probRuns"] as? [[String: Any]])
            let expected = try #require(entry["expected"] as? [[String: Any]])

            var probs: [Float] = []
            for run in probRuns {
                let p = Float(try #require((run["prob"] as? NSNumber)?.doubleValue))
                let count = try #require(run["count"] as? Int)
                probs.append(contentsOf: repeatElement(p, count: count))
            }

            var gate = WhistleSpeechGate()
            var emitted: [WhistleSegment] = []
            var probIndex = 0
            let totalSamples = probs.count * 512 + tailSamples
            let zeros = [Float](repeating: 0, count: totalSamples)
            emitted.append(contentsOf: gate.feed(zeros) { _ in
                let p = probs[probIndex]
                probIndex += 1
                return p
            })
            emitted.append(contentsOf: gate.flush())
            #expect(probIndex == probs.count, "\(id): expected every probability frame to be consumed")

            let want = try expected.map { item -> CohereFinal.Span in
                CohereFinal.Span(
                    startSample: try #require(item["startSample"] as? Int),
                    endSample: try #require(item["endSample"] as? Int),
                    reason: try #require(item["reason"] as? String)
                )
            }
            let got = emitted.map { CohereFinal.Span(startSample: $0.startSample, endSample: $0.endSample, reason: $0.reason) }
            #expect(got == want, "SpeechGate mismatch on \(id)")
        }
    }

    // MARK: - Stage 3a/4: whistle-policy-vectors.json (production placement, clamping, presence & ownership)

    @Test func whistlePolicyVectorsMatchProductionPlacementAndFiltering() throws {
        let root = try Self.loadJSON("whistle-policy-vectors.json")
        #expect(root["schema"] as? String == "cassini.transcription-parity.whistle.v1")
        let cases = try #require(root["cases"] as? [[String: Any]])
        #expect(cases.count == 8)

        for entry in cases {
            let id = try #require(entry["id"] as? String)
            let offsetMs = try #require((entry["offsetMs"] as? NSNumber)?.doubleValue)
            let speaker = try #require(entry["speaker"] as? String)
            let audioEndMs = (entry["audioEndMs"] as? NSNumber)?.int64Value

            let presence: [Range<Int64>]? = (entry["presence"] as? [[Int]])?.map { Int64($0[0])..<Int64($0[1]) }
            let ownership: [CohereFinal.OwnershipWindow]? = (entry["ownershipWindows"] as? [[Any]])?.map { row in
                let start = (row[0] as! NSNumber).doubleValue
                let end = (row[1] as? NSNumber)?.doubleValue
                return CohereFinal.OwnershipWindow(startMs: start, endMs: end)
            }
            let origin = CohereFinal.frame(offsetMs: offsetMs, rate: CohereFinal.rate)
            let sessionPresence = presence?.map { ($0.lowerBound + origin)..<($0.upperBound + origin) }
            let mask = try ownership.map {
                try CohereFinal.FrameMask(intervals: $0, rate: CohereFinal.rate, offsetMs: Double(origin) / 16.0)
            }

            let segmentsRaw = try #require(entry["segments"] as? [[String: Any]])
            var items: [Word] = []
            for seg in segmentsRaw {
                let startSample = try #require(seg["startSample"] as? Int)
                let endSample = try #require(seg["endSample"] as? Int)
                let rawWords = try #require(seg["coldRelativeWords"] as? [[String: Any]]).map { w in
                    CohereRawWord(
                        text: w["text"] as! String,
                        startMs: (w["startMs"] as! NSNumber).int64Value,
                        endMs: (w["endMs"] as! NSNumber).int64Value
                    )
                }
                let placed = CohereFinal.placeWords(
                    raw: CohereRecognizedWords(text: "", words: rawWords),
                    segment: CohereFinal.Span(startSample: startSample, endSample: endSample),
                    sampleCount: endSample - startSample,
                    offsetMs: offsetMs,
                    audioEndMs: audioEndMs,
                    speaker: speaker
                )
                let present = CohereFinal.presentWords(placed, sessionPresence: sessionPresence)
                if let mask {
                    items.append(contentsOf: present.filter { word in
                        let trackMid = 8 * (word.startMs + word.endMs) - origin
                        return !mask.sections(first: trackMid, count: 1).isEmpty
                    })
                } else {
                    items.append(contentsOf: present)
                }
            }

            let expectedCold = try #require(entry["expectedColdItems"] as? [[String: Any]]).map { w in
                Word(
                    w["speaker"] as! String,
                    (w["startMs"] as! NSNumber).int64Value,
                    (w["endMs"] as! NSNumber).int64Value,
                    w["text"] as! String
                )
            }
            #expect(items == expectedCold, "\(id): placed items")
        }
    }

    // MARK: - Stage 3b: parakeet-policy-vectors.json

    @Test func parakeetTokenAssemblyAndOverlapVectorsPass() throws {
        let root = try Self.loadJSON("parakeet-policy-vectors.json")
        #expect(root["schema"] as? String == "cassini.transcription-parity.parakeet.v1")

        let assemblyCases = try #require(root["tokenAssemblyCases"] as? [[String: Any]])
        #expect(assemblyCases.count == 2)
        for entry in assemblyCases {
            let id = try #require(entry["id"] as? String)
            let segmentStartSample = try #require(entry["segmentStartSample"] as? Int)
            let offsetMs = try #require((entry["offsetMs"] as? NSNumber)?.doubleValue)
            let speaker = try #require(entry["speaker"] as? String)
            let audioEndMs = (entry["audioEndMs"] as? NSNumber)?.int64Value
            let tokensRaw = try #require(entry["tokens"] as? [[String: Any]])

            let tokens = try tokensRaw.map { try #require($0["token"] as? String) }
            let timestamps = try tokensRaw.map { Float(try #require(($0["ts"] as? NSNumber)?.doubleValue)) }
            let durations = try tokensRaw.map { Float(try #require(($0["dur"] as? NSNumber)?.doubleValue)) }

            let decoded = try TokenWords.timedWordsFromTokens(tokens, timestamps: timestamps, durations: durations)
            let rawWords = decoded.map { CohereRawWord(text: $0.word.text, startMs: $0.word.startMs, endMs: $0.word.endMs) }
            let placed = CohereFinal.placeWords(
                raw: CohereRecognizedWords(text: "", words: rawWords),
                segment: CohereFinal.Span(startSample: segmentStartSample, endSample: segmentStartSample + 160_000),
                sampleCount: 160_000,
                offsetMs: offsetMs,
                audioEndMs: audioEndMs,
                speaker: speaker
            )
            let expected = try #require(entry["expected"] as? [[String: Any]]).map { w in
                Word(
                    w["speaker"] as! String,
                    (w["startMs"] as! NSNumber).int64Value,
                    (w["endMs"] as! NSNumber).int64Value,
                    w["text"] as! String
                )
            }
            #expect(placed == expected, "Parakeet token assembly mismatch on \(id)")
        }

        // Window-overlap parity vectors run against `SeamMerge.merge` (matching Android #294).
        // On 28 s phone Parakeet windows, iOS keeps `SeamMerge.splice` with `requireTemporalOverlap: false`
        // to protect against real-device 220–300 ms shifts and preserve "do not stop" (see `docs/differences.md`, D-1366).
        let overlapCases = try #require(root["windowOverlapCases"] as? [[String: Any]])
        #expect(overlapCases.count == 3)
        for entry in overlapCases {
            let id = try #require(entry["id"] as? String)
            let windows = try #require(entry["windows"] as? [[String: Any]])
            var merged: [Word] = []
            for (idx, win) in windows.enumerated() {
                let overlapStart = (win["overlapStartMs"] as! NSNumber).int64Value
                let overlapEnd = (win["overlapEndMs"] as! NSNumber).int64Value
                let words = (win["words"] as! [[String: Any]]).map { w in
                    Word(
                        w["speaker"] as! String,
                        (w["startMs"] as! NSNumber).int64Value,
                        (w["endMs"] as! NSNumber).int64Value,
                        w["text"] as! String
                    )
                }
                merged = SeamMerge.merge(
                    merged,
                    words,
                    firstWindow: idx == 0,
                    windowStartMs: overlapStart,
                    overlapMs: max(0, overlapEnd - overlapStart)
                )
            }
            let expected = try #require(entry["expected"] as? [[String: Any]]).map { w in
                Word(
                    w["speaker"] as! String,
                    (w["startMs"] as! NSNumber).int64Value,
                    (w["endMs"] as! NSNumber).int64Value,
                    w["text"] as! String
                )
            }
            #expect(merged == expected, "Parakeet overlap merge mismatch on \(id)")
        }
    }

    // MARK: - Stage 3c: cohere-policy-vectors.json

    @Test func importedEmptyResultStates() throws {
        let url = try Self.parityRoot().appendingPathComponent("cohere-policy-vectors.json")
        let root = try JSON.parseObject(String(contentsOf: url, encoding: .utf8))
        let body = Transcript([], language: "und")
        let first = try PortableFixtures.document([], title: "Test", language: "und")
        let second = try ZirmetoDocument.create(first, transcript: body, title: "Test",
                                                processing: JSONObject(), existing: ZirmetoDocument.read(first))
        let base = ZirmetoDocument.read(second)
        let primary = try #require(base.defaultId)
        let alternate = try #require(base.variants.first(where: { $0.id != primary })?.id)
        let cases = try root.array("emptyResultCases")
        #expect(cases.count == 17)
        for row in cases {
            let item = try #require(row.object)
            let name = try item.string("id")
            let expected = try item.object("expected")
            let complete = try expected.string("state") == "completedNoSpeech"
            let metadata = try item.object("x").serialized()
                .replacingOccurrences(of: #""t1""#, with: JSON.string(primary).serialized())
                .replacingOccurrences(of: #""t2""#, with: JSON.string(alternate).serialized())
            var document = base
            document.manifest?["x"] = .object(try JSON.parseObject(metadata))
            let portable = try #require(PortableTranscript(document))
            var note = ImportedNote.make(id: UUID(), displayName: nil, fallbackTitle: "Test", sha256: "",
                                         importedAt: Date(), audio: .init(filename: "test.opus", duration: 1), document: portable)
            #expect(!ImportedNote.wantsTranscription(note), "\(name)")
            if try item.string("selectedId") == "t2" {
                let id = try #require(note.versions?.first(where: { $0.portableID == alternate })?.id)
                note.selectVersion(id)
            }
            note = try JSONDecoder().decode(Note.self, from: JSONEncoder().encode(note))
            #expect(note.status == (complete ? .ready : .audioOnly), "\(name)")
            #expect(!ImportedNote.wantsTranscription(note), "\(name)")
            #expect(note.recordingDetails?.writingDown?.transcriptStyle?.rawValue == expected["style"]?.string, "\(name)")
            let status = RowStatus.of(RowFacts(note, jobState: nil, activeNoteID: nil))
            #expect(status == (complete ? .transcribed : .audioOnly), "\(name)")
            #expect(RowStatus.of(RowFacts(note, jobState: .queued, activeNoteID: nil)) == .queued)
            let mode = NoteMode.of(note, job: nil)
            #expect(mode == (complete ? .reading : .audioOnly), "\(name)")
            #expect(note.saysNoSpeech(in: mode) == complete, "\(name)")
            #expect(TranscribeRow.of(note, job: nil) == (complete ? .transcribeAgain : .transcribe), "\(name)")
            if !complete {
                #expect(LibraryMapping.transcribeAction(note, job: nil, voiceModelReady: false) == .transcribe)
                // Earlier builds persisted .ready for every readable document.
                note.status = .ready
                #expect(RowStatus.of(RowFacts(note, jobState: nil, activeNoteID: nil)) == .audioOnly)
                #expect(NoteMode.of(note, job: nil) == .audioOnly)
            }
            #expect(note.hasDocument && note.versionCount == 2)
            if name == "sibling-only" {
                let id = try #require(note.selectedVersionID)
                let sibling = try #require(note.versions?.first(where: { $0.id != id }))
                note.selectVersion(sibling.id)
                #expect(note.saysNoSpeech(in: NoteMode.of(note, job: nil)))
                #expect(note.status == .ready)
                note.selectVersion(id)
                #expect(note.status == .audioOnly)
                #expect(NoteMode.of(note, job: nil) == .audioOnly)
            }
        }
    }

    @Test func portableTranscriptStyleBindings() throws {
        let url = try Self.parityRoot().appendingPathComponent("cohere-policy-vectors.json")
        let root = try JSON.parseObject(String(contentsOf: url, encoding: .utf8))
        let empty = try root.array("emptyResultCases")
        #expect(empty.count == 17)
        for row in empty {
            let item = try #require(row.object)
            let expected = try item.object("expected"), selected = try #require(item["selectedId"]?.string)
            let values = TranscriptStyleIndex.read(x: try item.object("x"), defaultID: item["defaultId"]?.string,
                                                   payloads: try item.object("payloads"), allTimedBodiesEmpty: true)
            let actual = values[Data(selected.utf8)]
            #expect(actual?.rawValue == expected["style"]?.string, "\(item["id"]?.string ?? "")")
            #expect((actual == nil ? "none" : "completedNoSpeech") == expected["state"]?.string)
        }
        for key in ["portableCases", "portableFileCases"] {
            let rows = try root.array(key)
            #expect(rows.count == (key == "portableCases" ? 5 : 14))
            for row in rows {
                let item = try #require(row.object)
                let expected = try item.object("expected")
                var x = item["x"]?.object ?? JSONObject()
                var payloads = item["payloads"]?.object ?? JSONObject()
                if key == "portableCases" {
                    // The original vectors describe an unbound Library write-down.
                    let details = JSONObject([("writingDown", try #require(item["writingDown"]))])
                    var native = JSONObject([("schema", .int(1)),
                                             ("meeting", .object(JSONObject([("recordingDetails", .object(details))])))])
                    native["transcriptStyles"] = item["transcriptStyles"]
                    x["codemyriad.io"] = .object(native)
                    for id in expected.keys { payloads[id] = .string(String(repeating: "a", count: 64)) }
                }
                let actual = TranscriptStyleIndex.read(x: x, defaultID: item["defaultId"]?.string, payloads: payloads)
                for (id, value) in expected.pairs {
                    #expect(actual[Data(id.utf8)]?.rawValue == value.string, "\(item["id"]?.string ?? "") \(id)")
                }
            }
        }
    }

    @Test func styleWritesPreserveOpaquePrivateData() throws {
        let payloads = JSONObject([("t", .string(String(repeating: "a", count: 64)))])
        let known: [Data: TranscriptStyle] = [Data("t".utf8): .clean]
        for value in [JSON.null, .bool(false), .string("future"), .array([])] {
            var x = JSONObject([("codemyriad.io", value), ("gocassini.com", value)])
            let original = x
            TranscriptStyleIndex.write(known, x: &x, defaultID: "t", payloads: payloads)
            #expect(x == original)
            let invalid = JSONObject([("writingDown", value)])
            let shared = JSONObject([("recordingDetails", .object(invalid))])
            x["gocassini.com"] = .object(shared)
            TranscriptStyleIndex.write(known, x: &x, defaultID: "t", payloads: payloads)
            #expect(x["gocassini.com"]?.object?["recordingDetails"]?.object?["writingDown"] == value)
            #expect(x["gocassini.com"]?.object?["transcriptStylePayloads"] == nil)
            #expect(TranscriptStyleIndex.read(x: x, defaultID: "t", payloads: payloads).isEmpty)

            let versions = JSONObject(["a", "b", "c"].map { ($0, JSON.string(String(repeating: $0, count: 64))) })
            let old = JSONObject([("b", JSON.string("clean")), ("c", .string("verbatim"))])
            let native = JSONObject([("schema", JSON.number("1")), ("meeting", .object(JSONObject())),
                                     ("transcriptStyles", .object(old))])
            x = JSONObject([("codemyriad.io", .object(native)), ("gocassini.com", value)])
            let surviving: [Data: TranscriptStyle] = [Data("c".utf8): .verbatim]
            TranscriptStyleIndex.write(surviving, x: &x, defaultID: "a", payloads: versions)
            #expect(x["gocassini.com"] == value)
            #expect(TranscriptStyleIndex.read(x: x, defaultID: "a", payloads: versions) == surviving)
        }
    }

    @Test func portableTranscriptStyleWrites() throws {
        let url = try Self.parityRoot().appendingPathComponent("cohere-policy-vectors.json")
        let root = try JSON.parseObject(String(contentsOf: url, encoding: .utf8))
        let rows = try root.array("portableWriteCases")
        #expect(rows.count == 8)
        for row in rows {
            let item = try #require(row.object)
            let before = try item.object("before"), action = try item.object("action"), after = try item.object("after")
            var x = try before.object("x")
            let previous = try before.object("payloads")
            var known = TranscriptStyleIndex.read(x: x, defaultID: try before.string("defaultId"), payloads: previous)
            let operation = try action.string("op")
            if operation == "strip" {
                #expect(!known.isEmpty)
                #expect(try TranscriptStyleIndex.read(x: after.object("x"), defaultID: after.string("defaultId"),
                                                      payloads: after.object("payloads")).isEmpty)
                continue
            }
            if operation == "firstRename" {
                x["codemyriad.io"] = .object(JSONObject([("schema", .int(1)), ("meeting", .object(JSONObject()))]))
                #expect(try TranscriptStyleIndex.read(x: x, defaultID: after.string("defaultId"),
                                                      payloads: after.object("payloads")) == known)
            } else {
                if operation == "put" {
                    known[Data(try action.string("id").utf8)] = action["style"]?.string.flatMap(TranscriptStyle.init(rawValue:))
                }
                if let nativeWrite = action["nativeWrite"] {
                    var native = try x.object("codemyriad.io")
                    var meeting = try native.object("meeting")
                    meeting["recordingDetails"] = .object(JSONObject([("writingDown", nativeWrite)]))
                    native["meeting"] = .object(meeting)
                    x["codemyriad.io"] = .object(native)
                }
                // The caller supplies the new descriptors after a successful edit.
                try TranscriptStyleIndex.write(known, x: &x, defaultID: after.string("defaultId"),
                                               payloads: after.object("payloads"))
            }
            let expected = try after.object("x")
            #expect(x == expected, "\(item["id"]?.string ?? "")")
        }
    }

    @Test func cohereExtendedPolicyVectorsPass() throws {
        let root = try Self.loadJSON("cohere-policy-vectors.json")
        #expect(root["schema"] as? String == "cassini.transcription-parity.cohere.v1")

        let profileCases = try #require(root["profileSelectionCases"] as? [[String: Any]])
        #expect(profileCases.count == 4)
        for entry in profileCases {
            let id = try #require(entry["id"] as? String)
            let raw = entry["rawProfile"] as? String
            let expected = try #require(entry["expected"] as? String)
            let resolved = CohereFinalProfile.parse(raw) ?? .default
            #expect(resolved.rawValue == expected, "Profile selection mismatch on \(id)")
        }

        let spanCases = try #require(root["spanCases"] as? [[String: Any]])
        #expect(spanCases.count == 7)
        for entry in spanCases {
            let id = try #require(entry["id"] as? String)
            let spans = try #require(entry["spans"] as? [[String: Any]]).map { item -> CohereFinal.Span in
                CohereFinal.Span(
                    startSample: try #require(item["startSample"] as? Int),
                    endSample: try #require(item["endSample"] as? Int),
                    reason: try #require(item["reason"] as? String)
                )
            }
            let expected = try #require(entry["expected"] as? [[[String: Any]]]).map { group -> [CohereFinal.Span] in
                try group.map { item -> CohereFinal.Span in
                    CohereFinal.Span(
                        startSample: try #require(item["startSample"] as? Int),
                        endSample: try #require(item["endSample"] as? Int),
                        reason: try #require(item["reason"] as? String)
                    )
                }
            }
            #expect(CohereFinal.groups(spans: spans) == expected, "Cohere span preservation mismatch on \(id)")
        }
    }

    // MARK: - Stage 5 & 6: formatting-and-language-vectors.json

    @Test func formattingLanguageAndStageDiffVectorsPass() throws {
        let root = try Self.loadJSON("formatting-and-language-vectors.json")
        #expect(root["schema"] as? String == "cassini.transcription-parity.formatting-and-language.v1")
        #expect(root["lidAssetSha256"] as? String == CohereLanguage.pinnedModelSHA256)

        // D47 quote normalization & turn grouping
        let quoteCases = try #require(root["quoteNormalizationCases"] as? [[String: Any]])
        for entry in quoteCases {
            let id = try #require(entry["id"] as? String)
            let items = try #require(entry["items"] as? [[String: Any]]).map { w in
                Word(w["speaker"] as! String, (w["startMs"] as! NSNumber).int64Value, (w["endMs"] as! NSNumber).int64Value, w["text"] as! String)
            }
            let expectedItems = try #require(entry["expectedItems"] as? [[String: Any]]).map { w in
                Word(w["speaker"] as! String, (w["startMs"] as! NSNumber).int64Value, (w["endMs"] as! NSNumber).int64Value, w["text"] as! String)
            }
            let normalized = CohereFinal.normalizeQuotes(items)
            #expect(normalized == expectedItems, "D47 quote normalization mismatch on \(id)")

            // Verify consecutive speaker turn grouping matches expectedTurns
            let expectedTurns = try #require(entry["expectedTurns"] as? [[String: Any]])
            var turns: [(speaker: String, startMs: Int64, endMs: Int64, wordCount: Int, text: String)] = []
            for w in normalized {
                if let last = turns.last, last.speaker == w.speaker {
                    turns[turns.count - 1] = (
                        speaker: last.speaker,
                        startMs: last.startMs,
                        endMs: max(last.endMs, w.endMs),
                        wordCount: last.wordCount + 1,
                        text: last.text + " " + w.text
                    )
                } else {
                    turns.append((speaker: w.speaker, startMs: w.startMs, endMs: w.endMs, wordCount: 1, text: w.text))
                }
            }
            #expect(turns.count == expectedTurns.count, "\(id): turn count")
            for (got, want) in zip(turns, expectedTurns) {
                #expect(got.speaker == want["speaker"] as? String, "\(id): turn speaker")
                #expect(got.startMs == (want["startMs"] as? NSNumber)?.int64Value, "\(id): turn startMs")
                #expect(got.endMs == (want["endMs"] as? NSNumber)?.int64Value, "\(id): turn endMs")
                #expect(got.wordCount == want["wordCount"] as? Int, "\(id): turn wordCount")
                #expect(got.text == want["text"] as? String, "\(id): turn text")
            }
        }

        // Offline lid.176.ftz tokenization & blocking through production CohereLanguage.Evidence
        let tokCases = try #require(root["lidTokenizationCases"] as? [[String: Any]])
        for entry in tokCases {
            let id = try #require(entry["id"] as? String)
            let words = try #require(entry["words"] as? [[String: Any]]).map { $0["text"] as! String }
            let expectedTokens = try #require(entry["expectedTokens"] as? [String])
            let expectedBlockLengths = try #require(entry["expectedBlockLengths"] as? [Int])
            let tokens = CohereLanguage.tokenize(words)
            #expect(tokens == expectedTokens, "LID tokens mismatch on \(id)")
            let seenLengths = Mutex<[Int]>([])
            var evidence = CohereLanguage.Evidence { block in
                seenLengths.withLock { $0.append(block.count) }
                return nil
            }
            evidence.add(track: 0, texts: words)
            _ = evidence.finish()
            #expect(seenLengths.withLock { $0 } == expectedBlockLengths, "LID blocks mismatch on \(id)")
        }

        // Offline lid.176.ftz aggregation & degradation through production CohereLanguage.Evidence
        #expect(throws: CohereLanguage.LoadError.hashMismatch) {
            _ = try CohereLanguage.Classifier(data: Data("corrupt".utf8))
        }
        let aggCases = try #require(root["lidAggregationCases"] as? [[String: Any]])
        for entry in aggCases {
            let id = try #require(entry["id"] as? String)
            let available = try #require(entry["assetAvailable"] as? Bool)
            let sha = try #require(entry["assetSha256"] as? String)
            let predsRaw = try #require(entry["trackBlockPredictions"] as? [[[String: Any]]])
            var scripted: [String: (label: String, probability: Double)] = [:]
            for (trackIdx, track) in predsRaw.enumerated() {
                for (blockIdx, item) in track.enumerated() {
                    scripted["t\(trackIdx)b\(blockIdx)"] = (
                        label: item["label"] as! String,
                        probability: (item["probability"] as! NSNumber).doubleValue
                    )
                }
            }
            let assetValid = available && sha == CohereLanguage.pinnedModelSHA256
            let table = scripted
            var evidence = CohereLanguage.Evidence { block in
                guard assetValid, let key = block.first, let pred = table[key] else { return nil }
                return pred.probability >= CohereLanguage.confidenceThreshold ? pred.label : nil
            }
            for (trackIdx, track) in predsRaw.enumerated() {
                for blockIdx in track.indices {
                    let marker = "t\(trackIdx)b\(blockIdx)"
                    evidence.add(track: trackIdx, texts: Array(repeating: marker, count: CohereLanguage.blockSize))
                }
            }
            let expectedLabel = try #require(entry["expectedLabel"] as? String)
            #expect(evidence.finish() == expectedLabel, "LID aggregation mismatch on \(id)")
        }

        // End-to-end offline lid.176.ftz track-order invariance (moved from retired cohere-final-v1/policy.json in D-1390)
        let endToEndCases = try #require(root["lidEndToEndCases"] as? [[String: Any]])
        #expect(endToEndCases.count == 4)
        for entry in endToEndCases {
            let tracks = try #require(entry["tracks"] as? [String])
            let expectedLabel = try #require(entry["expectedLabel"] as? String)
            for reversed in [false, true] {
                var evidence = CohereLanguage.Evidence()
                let enumerated = Array(tracks.enumerated())
                let ordered = reversed ? Array(enumerated.reversed()) : enumerated
                for (track, text) in ordered {
                    let words = text.split(whereSeparator: \.isWhitespace).map { Word("", 0, 100, String($0)) }
                    evidence.add(track: track, words: words)
                }
                #expect(evidence.finish() == expectedLabel, "LID end-to-end mismatch (reversed=\(reversed)): \(tracks)")
            }
        }
    }

    // MARK: - Long-input linearity (BUG-CLASSES #1, #17 — no wall-clock assertion)

    @Test func quoteNormalizationHandlesLongTranscriptLinearly() {
        // 100k words across alternating speaker runs with paired and orphan straight quotes.
        let count = 100_000
        var words: [Word] = []
        words.reserveCapacity(count)
        for i in 0..<count {
            let speaker = (i / 20) % 2 == 0 ? "me" : "others"
            let text: String
            switch i % 20 {
            case 0: text = "\"hello"
            case 5: text = "world\""
            case 19: text = "\""
            default: text = "w\(i)"
            }
            words.append(Word(speaker, Int64(i * 100), Int64(i * 100 + 80), text))
        }

        let normalized = CohereFinal.normalizeQuotes(words)
        // Every 20th word was a lone orphan '"' and must be dropped (5,000 dropped).
        #expect(normalized.count == count - count / 20)
        #expect(normalized.allSatisfy { !$0.text.isEmpty && !$0.text.contains("\"") })
    }
}
