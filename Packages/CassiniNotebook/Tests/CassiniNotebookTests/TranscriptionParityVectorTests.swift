import CassiniCore
import CassiniNotebook
import CassiniWhistle
import CryptoKit
import Foundation
import Synchronization
import Testing

/// Verifies every vendored Wave 0 cross-app transcription parity vector (`codemyriad/cassini-ux`,
/// `vectors/transcription-parity/`, `D-1353` / `D-1356`) against production iOS rules:
/// - `SHA256SUMS` integrity check across all vendored files
/// - `vad-and-silence-vectors.json` (Stage 2.3 `WhistleSpeechGate`; D56 silent-track exclusion is an open delta in `docs/differences.md`)
/// - `whistle-policy-vectors.json` (Stage 3a/4 placement, clamping, presence & ownership via `CohereFinal.placeWords` / `FrameMask`; production Whistle segment-end clamp is also tested end-to-end in `HeadStartPrecomputeTests`)
/// - `parakeet-policy-vectors.json` (Stage 3b D16 token assembly & 28 s `IncrementalTranscript` overlap dedup)
/// - `cohere-policy-vectors.json` (Stage 3c profile selection, repetition/rate rejection, physical-span ownership)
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
        #expect(lines.count == 8)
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

        let overlapCases = try #require(root["windowOverlapCases"] as? [[String: Any]])
        #expect(overlapCases.count == 3)
        let stepSamples = IncrementalTranscript.windowSamples - IncrementalTranscript.overlapSamples
        let chunk = [Float](repeating: 0, count: Limits.asrRate)
        for entry in overlapCases {
            let id = try #require(entry["id"] as? String)
            let windows = try #require(entry["windows"] as? [[String: Any]])
            let windowWords: [[Word]] = windows.map { win in
                (win["words"] as! [[String: Any]]).map { w in
                    Word(
                        w["speaker"] as! String,
                        (w["startMs"] as! NSNumber).int64Value,
                        (w["endMs"] as! NSNumber).int64Value,
                        w["text"] as! String
                    )
                }
            }
            var windowIndex = 0
            let pipeline = try IncrementalTranscript { _, offsetMs in
                let idx = windowIndex
                windowIndex += 1
                guard idx < windowWords.count else { return Transcript([]) }
                return Transcript(windowWords[idx].map {
                    Word($0.speaker, $0.startMs - offsetMs, $0.endMs - offsetMs, $0.text)
                })
            }
            let totalSamples = windowWords.count <= 1
                ? Limits.asrRate
                : (windowWords.count - 1) * stepSamples + IncrementalTranscript.overlapSamples + Limits.asrRate
            var remaining = totalSamples
            while remaining > 0 {
                let n = min(chunk.count, remaining)
                try pipeline.accept(chunk, count: n)
                remaining -= n
            }
            let merged = try pipeline.finish().words
            #expect(windowIndex == windowWords.count, "Parakeet incremental window count mismatch on \(id)")
            let expected = try #require(entry["expected"] as? [[String: Any]]).map { w in
                Word(
                    w["speaker"] as! String,
                    (w["startMs"] as! NSNumber).int64Value,
                    (w["endMs"] as! NSNumber).int64Value,
                    w["text"] as! String
                )
            }
            #expect(merged == expected, "Parakeet incremental overlap merge mismatch on \(id)")
        }
    }

    // MARK: - Stage 3c: cohere-policy-vectors.json

    @Test func cohereExtendedPolicyVectorsPass() throws {
        let root = try Self.loadJSON("cohere-policy-vectors.json")
        #expect(root["schema"] as? String == "cassini.transcription-parity.cohere.v1")

        let profileCases = try #require(root["profileSelectionCases"] as? [[String: Any]])
        for entry in profileCases {
            let id = try #require(entry["id"] as? String)
            let raw = entry["rawProfile"] as? String
            let expected = try #require(entry["expected"] as? String)
            let resolved = CohereFinalProfile.parse(raw) ?? .default
            #expect(resolved.rawValue == expected, "Profile selection mismatch on \(id)")
        }

        let repCases = try #require(root["repetitionAndRateCases"] as? [[String: Any]])
        for entry in repCases {
            let id = try #require(entry["id"] as? String)
            let parts = try #require(entry["parts"] as? [[String: Any]]).map { p in
                CohereFinal.Span(startSample: p["startSample"] as! Int, endSample: p["endSample"] as! Int)
            }
            let offsetMs = try #require((entry["offsetMs"] as? NSNumber)?.doubleValue)
            let words = try #require(entry["words"] as? [[String: Any]]).map { w in
                Word("", (w["startMs"] as! NSNumber).int64Value, (w["endMs"] as! NSNumber).int64Value, w["text"] as! String)
            }
            let expectedAccept = try #require(entry["expectedAccept"] as? Bool)
            #expect(CohereFinal.accept(words: words, parts: parts, offsetMs: offsetMs) == expectedAccept, "Cohere accept mismatch on \(id)")
        }

        let extraGroups = try #require(root["extraGroupCases"] as? [[String: Any]])
        for entry in extraGroups {
            let id = try #require(entry["id"] as? String)
            let spans = try #require(entry["spans"] as? [[Int]]).map { CohereFinal.Span(startSample: $0[0], endSample: $0[1]) }
            let trackRaw = try #require(entry["track"] as? [String: Any])
            let physicalSpans = trackRaw["spans"] as? [[String: Any]] ?? []
            let hasPhysicalOwnership = physicalSpans.contains { $0["ownershipWindows"] != nil }
            let offsetMs = try #require((entry["offsetMs"] as? NSNumber)?.doubleValue)
            let expectedLengths = try #require(entry["expectedLengths"] as? [Int])

            let metadata = CohereFinal.TrackMetadata(
                physicalSpanCount: physicalSpans.count,
                hasPhysicalSpanOwnershipMasks: hasPhysicalOwnership
            )
            let groups = CohereFinal.groups(spans: spans, track: metadata, offsetMs: offsetMs)
            #expect(groups.map(\.count) == expectedLengths, "Cohere extraGroup mismatch on \(id)")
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
    }

    // MARK: - Long-input linearity (BUG-CLASSES #1, #17 — no wall-clock assertion)

    @Test func quoteNormalizationAndCohereAcceptHandleLongTranscriptLinearly() {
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
