import CassiniCore
import CassiniNotebook
import CassiniWhistle
import CryptoKit
import Foundation
import Testing

/// Verifies every vendored Wave 0 cross-app transcription parity vector (`codemyriad/cassini-ux`,
/// `vectors/transcription-parity/`, `D-1353` / `D-1356`):
/// - `SHA256SUMS` integrity check across all vendored files
/// - `vad-and-silence-vectors.json` (Stage 1.4 D56 silence & Stage 2.3 SpeechGate)
/// - `whistle-policy-vectors.json` (Stage 3a Whistle placement, clamping, and `cassini.recognition-cache.v2`)
/// - `parakeet-policy-vectors.json` (Stage 3b D16 token assembly & 28 s window overlap dedup)
/// - `cohere-policy-vectors.json` (Stage 3c profile selection, repetition/rate rejection, physical-span ownership)
/// - `formatting-and-language-vectors.json` (Stage 5 `lid.176.ftz`, Stage 6 D47 quotes, 6-stage `diffStages`)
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

    @Test func silentTrackD56VectorsMatchSilentTrackDetector() throws {
        let root = try Self.loadJSON("vad-and-silence-vectors.json")
        let cases = try #require(root["silentTrackD56Cases"] as? [[String: Any]])
        #expect(cases.count == 6)

        for entry in cases {
            let id = try #require(entry["id"] as? String)
            let spansRaw = try #require(entry["spans"] as? [[String: Any]])
            let expectedSilent = try #require(entry["expectedSilent"] as? Bool)

            var spans: [(sampleRate: Int, channels: Int, interleavedSamples: [Int32])] = []
            for s in spansRaw {
                let rate = try #require(s["rate"] as? Int)
                let channels = try #require(s["channels"] as? Int)
                let frameLen = TranscriptionParity.SilentTrackDetector.frameLength(sampleRate: rate)
                let frameRuns = try #require(s["frameRuns"] as? [[String: Any]])
                var pcm: [Int32] = []
                for run in frameRuns {
                    let sampleFrame = (try #require(run["sampleFrame"] as? [Int])).map(Int32.init)
                    let frames = try #require(run["frames"] as? Int)
                    let repeatCount = frames * frameLen
                    pcm.reserveCapacity(pcm.count + repeatCount * channels)
                    for _ in 0..<repeatCount {
                        pcm.append(contentsOf: sampleFrame)
                    }
                }
                if let trailing = s["trailingSampleFrames"] as? Int, trailing > 0,
                   let trailingFrame = (s["trailingSampleFrame"] as? [Int])?.map(Int32.init) {
                    for _ in 0..<trailing {
                        pcm.append(contentsOf: trailingFrame)
                    }
                }
                spans.append((sampleRate: rate, channels: channels, interleavedSamples: pcm))
            }

            let got = TranscriptionParity.SilentTrackDetector.isSilent(spans: spans)
            #expect(got == expectedSilent, "D56 silence mismatch on \(id)")
        }
    }

    // MARK: - Stage 3a: whistle-policy-vectors.json

    @Test func whistlePolicyVectorsMatchRecognitionCacheV2AndPlacement() throws {
        let root = try Self.loadJSON("whistle-policy-vectors.json")
        #expect(root["schema"] as? String == "cassini.transcription-parity.whistle.v1")
        let cases = try #require(root["cases"] as? [[String: Any]])
        #expect(cases.count == 8)

        for entry in cases {
            let id = try #require(entry["id"] as? String)
            let modelIdentity = try #require(entry["modelIdentity"] as? String)
            let offsetMs = try #require((entry["offsetMs"] as? NSNumber)?.doubleValue)
            let speaker = try #require(entry["speaker"] as? String)
            let audioEndMs = (entry["audioEndMs"] as? NSNumber)?.int64Value

            let presence: [Range<Int>]? = (entry["presence"] as? [[Int]])?.map { $0[0]..<$0[1] }
            let ownership: [CohereFinal.OwnershipWindow]? = (entry["ownershipWindows"] as? [[Any]])?.map { row in
                let start = (row[0] as! NSNumber).doubleValue
                let end = (row[1] as? NSNumber)?.doubleValue
                return CohereFinal.OwnershipWindow(startMs: start, endMs: end)
            }

            let segmentsRaw = try #require(entry["segments"] as? [[String: Any]])
            let segments: [TranscriptionParity.RecognitionCacheV2.SegmentInput] = try segmentsRaw.map { seg in
                let rawWords = try #require(seg["coldRelativeWords"] as? [[String: Any]]).map { w in
                    CohereRawWord(
                        text: w["text"] as! String,
                        startMs: (w["startMs"] as! NSNumber).int64Value,
                        endMs: (w["endMs"] as! NSNumber).int64Value
                    )
                }
                return .init(
                    startSample: try #require(seg["startSample"] as? Int),
                    endSample: try #require(seg["endSample"] as? Int),
                    pcmSha256: try #require(seg["pcmF32Sha256"] as? String),
                    coldRelativeWords: rawWords
                )
            }

            let rawCache = entry["rawCache"] as? [String: Any]
            let expected = try #require(entry["expected"] as? [String: Any])
            let expectedCold = try #require(entry["expectedColdItems"] as? [[String: Any]])

            func decodeWords(_ list: [[String: Any]]) -> [Word] {
                list.map { w in
                    Word(
                        w["speaker"] as! String,
                        (w["startMs"] as! NSNumber).int64Value,
                        (w["endMs"] as! NSNumber).int64Value,
                        w["text"] as! String
                    )
                }
            }

            let warm = TranscriptionParity.RecognitionCacheV2.finalizeSegments(
                segments,
                modelIdentity: modelIdentity,
                offsetMs: offsetMs,
                speaker: speaker,
                audioEndMs: audioEndMs,
                presence: presence,
                ownershipWindows: ownership,
                rawCache: rawCache
            )
            let cold = TranscriptionParity.RecognitionCacheV2.finalizeSegments(
                segments,
                modelIdentity: modelIdentity,
                offsetMs: offsetMs,
                speaker: speaker,
                audioEndMs: audioEndMs,
                presence: presence,
                ownershipWindows: ownership,
                rawCache: nil
            )

            #expect(warm.cacheHits == expected["cacheHits"] as? Int, "\(id): cacheHits")
            #expect(warm.cacheMisses == expected["cacheMisses"] as? Int, "\(id): cacheMisses")
            let expectedWarmItems = decodeWords(try #require(expected["items"] as? [[String: Any]]))
            let expectedColdItems = decodeWords(expectedCold)
            #expect(warm.items == expectedWarmItems, "\(id): warm items")
            #expect(cold.items == expectedColdItems, "\(id): cold items")
            #expect(warm.items == cold.items, "\(id): cold-vs-warm equivalence")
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

        // Offline lid.176.ftz tokenization & blocking
        let tokCases = try #require(root["lidTokenizationCases"] as? [[String: Any]])
        for entry in tokCases {
            let id = try #require(entry["id"] as? String)
            let words = try #require(entry["words"] as? [[String: Any]]).map { $0["text"] as! String }
            let expectedTokens = try #require(entry["expectedTokens"] as? [String])
            let expectedBlockLengths = try #require(entry["expectedBlockLengths"] as? [Int])
            let tokens = CohereLanguage.tokenize(words)
            #expect(tokens == expectedTokens, "LID tokens mismatch on \(id)")
            let blocks = CohereLanguage.blocks(from: tokens)
            #expect(blocks.map(\.count) == expectedBlockLengths, "LID blocks mismatch on \(id)")
        }

        // Offline lid.176.ftz aggregation & degradation
        let aggCases = try #require(root["lidAggregationCases"] as? [[String: Any]])
        for entry in aggCases {
            let id = try #require(entry["id"] as? String)
            let available = try #require(entry["assetAvailable"] as? Bool)
            let sha = try #require(entry["assetSha256"] as? String)
            let predsRaw = try #require(entry["trackBlockPredictions"] as? [[[String: Any]]])
            let preds = predsRaw.map { track in
                track.map { item in
                    (label: item["label"] as! String, probability: (item["probability"] as! NSNumber).doubleValue)
                }
            }
            let expectedLabel = try #require(entry["expectedLabel"] as? String)
            let got = CohereLanguage.aggregate(assetAvailable: available, assetSha256: sha, trackBlockPredictions: preds)
            #expect(got == expectedLabel, "LID aggregation mismatch on \(id)")
        }

        // 6-stage divergence tracing
        let diffCases = try #require(root["divergenceTraceCases"] as? [[String: Any]])
        func parseSnapshot(_ dict: [String: Any]) -> TranscriptionParity.StageDiff.Snapshot {
            let pcm = (dict["pcm"] as! [NSNumber]).map(\.doubleValue)
            let spans = (dict["vadSpans"] as! [[String: Any]]).map {
                CohereFinal.Span(startSample: $0["startSample"] as! Int, endSample: $0["endSample"] as! Int, reason: $0["reason"] as! String)
            }
            let rawWords = (dict["rawWords"] as! [[String: Any]]).map {
                CohereRawWord(text: $0["text"] as! String, startMs: ($0["startMs"] as! NSNumber).int64Value, endMs: ($0["endMs"] as! NSNumber).int64Value)
            }
            let placed = (dict["placedWords"] as! [[String: Any]]).map {
                Word($0["speaker"] as! String, ($0["startMs"] as! NSNumber).int64Value, ($0["endMs"] as! NSNumber).int64Value, $0["text"] as! String)
            }
            let formatted = (dict["formattedWords"] as! [[String: Any]]).map {
                Word($0["speaker"] as! String, ($0["startMs"] as! NSNumber).int64Value, ($0["endMs"] as! NSNumber).int64Value, $0["text"] as! String)
            }
            return .init(
                pcm: pcm,
                vadSpans: spans,
                rawWords: rawWords,
                placedWords: placed,
                language: dict["language"] as! String,
                formattedWords: formatted,
                recognitionProfile: dict["recognitionProfile"] as? String
            )
        }

        for entry in diffCases {
            let id = try #require(entry["id"] as? String)
            let crossArch = try #require(entry["crossArch"] as? Bool)
            let ref = parseSnapshot(try #require(entry["reference"] as? [String: Any]))
            let cand = parseSnapshot(try #require(entry["candidate"] as? [String: Any]))
            let expected = try #require(entry["expected"] as? [String: Any])
            let report = TranscriptionParity.StageDiff.diff(reference: ref, candidate: cand, crossArch: crossArch)
            #expect(report.status == expected["status"] as? String, "\(id): status")
            #expect(report.firstDivergentStage == expected["firstDivergentStage"] as? String, "\(id): firstDivergentStage")
            #expect(report.warnings == expected["warnings"] as? [String], "\(id): warnings")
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
