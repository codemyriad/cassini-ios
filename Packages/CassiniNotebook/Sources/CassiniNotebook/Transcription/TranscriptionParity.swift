import CassiniCore
import CryptoKit
import Foundation

/// Cross-app transcription parity helpers (`contract/TRANSCRIPTION-PARITY.md`, `D-1353`).
public enum TranscriptionParity {
    // MARK: - Stage 1.4: D56 source-frame silent-track detection

    /// Exact source-frame silent-track detector (`TRANSCRIPTION-PARITY.md` §1.4, `D56`).
    /// Measures complete non-overlapping `floor(rate * 32 / 1000)` frames before downmix and before resampling.
    public enum SilentTrackDetector {
        public static let minimumAudibleFrames = 32

        /// Frame length in sample frames for one physical file at `sampleRate` Hz.
        public static func frameLength(sampleRate: Int) -> Int {
            guard sampleRate > 0 else { return 0 }
            return (sampleRate * 32) / 1000
        }

        /// Counts complete non-zero 32 ms frames across one physical file's interleaved source samples,
        /// stopping early once `limit` non-zero frames are found. Trailing partial frames are discarded.
        public static func countNonZeroFrames(
            interleavedSamples: [Int32],
            sampleRate: Int,
            channels: Int,
            limit: Int = minimumAudibleFrames
        ) -> Int {
            guard sampleRate > 0, channels > 0, limit > 0 else { return 0 }
            let framesPerWindow = frameLength(sampleRate: sampleRate)
            guard framesPerWindow > 0 else { return 0 }
            let totalSampleFrames = interleavedSamples.count / channels
            let completeWindows = totalSampleFrames / framesPerWindow
            let samplesPerWindow = framesPerWindow * channels
            var nonZero = 0
            for w in 0..<completeWindows {
                let base = w * samplesPerWindow
                var hasNonZero = false
                for i in base..<(base + samplesPerWindow) {
                    if interleavedSamples[i] != 0 {
                        hasNonZero = true
                        break
                    }
                }
                if hasNonZero {
                    nonZero += 1
                    if nonZero >= limit { return nonZero }
                }
            }
            return nonZero
        }

        /// True iff the sum of complete non-zero 32 ms source frames across all rotated spans is `< 32`.
        public static func isSilent(spans: [(sampleRate: Int, channels: Int, interleavedSamples: [Int32])]) -> Bool {
            var total = 0
            for span in spans {
                let remaining = minimumAudibleFrames - total
                guard remaining > 0 else { return false }
                total += countNonZeroFrames(
                    interleavedSamples: span.interleavedSamples,
                    sampleRate: span.sampleRate,
                    channels: span.channels,
                    limit: remaining
                )
            }
            return total < minimumAudibleFrames
        }
    }

    // MARK: - Stage 3a: cassini.recognition-cache.v2 validation & placement

    /// Pure `cassini.recognition-cache.v2` contract rules (`contract/HEAD-START-TRANSCRIPTION.md` §4.2–4.4,
    /// `contract/TRANSCRIPTION-PARITY.md` §3.1 & §5).
    public enum RecognitionCacheV2 {
        public static let format = "cassini.recognition-cache.v2"
        public static let maxModelIdentityBytes = 256
        public static let maxSegmentSamples = 240_128
        public static let maxCacheSegments = 4_096
        public static let maxCachedWords = 16_000
        public static let maxLanguageBytes = 64
        public static let maxRelativeWordMs: Int64 = 16_000

        public static func isValidModelIdentity(_ identity: String) -> Bool {
            guard !identity.isEmpty, identity.utf8.count <= maxModelIdentityBytes else { return false }
            return !identity.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\0" })
        }

        public static func segmentCacheKey(modelIdentity: String, pcmSha256: String, sampleCount: Int) -> String? {
            guard isValidModelIdentity(modelIdentity),
                  CommittedPrefix.isValidHex64(pcmSha256),
                  (1...maxSegmentSamples).contains(sampleCount) else {
                return nil
            }
            let preimage = "\(format)\n\(modelIdentity)\n\(pcmSha256)\n\(sampleCount)"
            return SHA256.hash(data: Data(preimage.utf8)).map { String(format: "%02x", $0) }.joined()
        }

        /// Strictly extracts a non-boolean JSON integer (rejecting `Bool` and non-integer `Double`s).
        private static func exactInt64(_ raw: Any?) -> Int64? {
            guard let num = raw as? NSNumber else { return nil }
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
            let d = num.doubleValue
            guard d.isFinite, d.rounded(.towardZero) == d,
                  d >= Double(Int64.min), d < Double(Int64.max) else { return nil }
            return num.int64Value
        }

        /// Validates a raw JSON cache entry and returns its decoded relative words if strictly valid.
        public static func validatedRelativeWords(
            key: String,
            entry: Any?,
            expectedModelIdentity: String,
            expectedPcmSha256: String,
            expectedSampleCount: Int
        ) -> [CohereRawWord]? {
            guard CommittedPrefix.isValidHex64(key),
                  let expectedKey = segmentCacheKey(
                    modelIdentity: expectedModelIdentity,
                    pcmSha256: expectedPcmSha256,
                    sampleCount: expectedSampleCount
                  ),
                  key == expectedKey,
                  let dict = entry as? [String: Any],
                  let sampleCount = exactInt64(dict["sampleCount"]),
                  sampleCount == Int64(expectedSampleCount),
                  (1...Int64(maxSegmentSamples)).contains(sampleCount),
                  dict["text"] is String,
                  let language = dict["language"] as? String,
                  !language.isEmpty, language.utf8.count <= maxLanguageBytes,
                  let rawWords = dict["relativeWords"] as? [Any],
                  rawWords.count <= maxCachedWords else {
                return nil
            }
            var parsed: [CohereRawWord] = []
            parsed.reserveCapacity(rawWords.count)
            for item in rawWords {
                guard let obj = item as? [String: Any],
                      let startMs = exactInt64(obj["startMs"]),
                      let endMs = exactInt64(obj["endMs"]),
                      let text = obj["text"] as? String,
                      !text.isEmpty,
                      startMs >= 0,
                      endMs >= startMs,
                      endMs <= maxRelativeWordMs else {
                    return nil
                }
                parsed.append(CohereRawWord(text: text, startMs: startMs, endMs: endMs))
            }
            return parsed
        }

        public struct SegmentInput: Sendable {
            public var startSample: Int
            public var endSample: Int
            public var pcmSha256: String
            public var coldRelativeWords: [CohereRawWord]

            public init(startSample: Int, endSample: Int, pcmSha256: String, coldRelativeWords: [CohereRawWord]) {
                self.startSample = startSample
                self.endSample = endSample
                self.pcmSha256 = pcmSha256
                self.coldRelativeWords = coldRelativeWords
            }
        }

        public struct FinalizeResult: Equatable, Sendable {
            public var cacheHits: Int
            public var cacheMisses: Int
            public var items: [Word]
        }

        /// Finalizes Whistle segments using verified `cassini.recognition-cache.v2` entries when present
        /// or cold relative words otherwise, applying identical Stage 4 placement, clamping, and presence/ownership filtering.
        public static func finalizeSegments(
            _ segments: [SegmentInput],
            modelIdentity: String,
            offsetMs: Double,
            speaker: String,
            audioEndMs: Int64?,
            presence: [Range<Int>]?,
            ownershipWindows: [CohereFinal.OwnershipWindow]?,
            rawCache: [String: Any]?
        ) -> FinalizeResult {
            let cacheSegments: [String: Any]
            if let rawCache,
               rawCache["format"] as? String == format,
               rawCache["model"] as? String == modelIdentity,
               let segs = rawCache["segments"] as? [String: Any],
               segs.count <= maxCacheSegments {
                cacheSegments = segs
            } else {
                cacheSegments = [:]
            }

            let origin = CohereFinal.frame(offsetMs: offsetMs, rate: CohereFinal.rate)
            let placedOffsetMs = Double(origin) / 16.0
            let mask = try? CohereFinal.FrameMask(intervals: ownershipWindows, rate: CohereFinal.rate, offsetMs: placedOffsetMs)
            let presenceStarts = presence?.map(\.lowerBound) ?? []

            var hits = 0
            var misses = 0
            var items: [Word] = []

            for seg in segments {
                let sampleCount = seg.endSample - seg.startSample
                let relWords: [CohereRawWord]
                if let key = segmentCacheKey(modelIdentity: modelIdentity, pcmSha256: seg.pcmSha256, sampleCount: sampleCount),
                   let cached = validatedRelativeWords(
                    key: key,
                    entry: cacheSegments[key],
                    expectedModelIdentity: modelIdentity,
                    expectedPcmSha256: seg.pcmSha256,
                    expectedSampleCount: sampleCount
                   ) {
                    relWords = cached
                    hits += 1
                } else {
                    relWords = seg.coldRelativeWords
                    misses += 1
                }

                let placed = CohereFinal.placeWords(
                    raw: CohereRecognizedWords(text: "", words: relWords),
                    segment: CohereFinal.Span(startSample: seg.startSample, endSample: seg.endSample),
                    sampleCount: sampleCount,
                    offsetMs: offsetMs,
                    audioEndMs: audioEndMs,
                    speaker: speaker
                )
                for word in placed {
                    let trackMid = 8 * (word.startMs + word.endMs) - origin
                    if let presence {
                        var low = 0, high = presenceStarts.count
                        while low < high {
                            let mid = (low + high) / 2
                            if Int64(presenceStarts[mid]) <= trackMid { low = mid + 1 } else { high = mid }
                        }
                        let idx = low - 1
                        if idx < 0 || trackMid >= Int64(presence[idx].upperBound) { continue }
                    }
                    if let mask {
                        if mask.sections(first: trackMid, count: 1).isEmpty { continue }
                    } else if ownershipWindows != nil {
                        continue
                    }
                    items.append(word)
                }
            }

            return FinalizeResult(cacheHits: hits, cacheMisses: misses, items: items)
        }
    }

    // MARK: - Stage 6: 6-stage divergence tracing

    /// Automated 6-stage divergence tracer (`TRANSCRIPTION-PARITY.md` §6):
    /// `PCM → VAD → rawDecode → placement → label → formatting`.
    public enum StageDiff {
        public static let pcmTolerance: Double = 1e-6
        public static let crossArchVadFrameSamples = 512
        public static let crossArchRawMsTolerance: Int64 = 10

        public struct Snapshot: Sendable {
            public var pcm: [Double]
            public var vadSpans: [CohereFinal.Span]
            public var rawWords: [CohereRawWord]
            public var placedWords: [Word]
            public var language: String
            public var formattedWords: [Word]
            public var recognitionProfile: String?

            public init(
                pcm: [Double],
                vadSpans: [CohereFinal.Span],
                rawWords: [CohereRawWord],
                placedWords: [Word],
                language: String,
                formattedWords: [Word],
                recognitionProfile: String? = nil
            ) {
                self.pcm = pcm
                self.vadSpans = vadSpans
                self.rawWords = rawWords
                self.placedWords = placedWords
                self.language = language
                self.formattedWords = formattedWords
                self.recognitionProfile = recognitionProfile
            }
        }

        public struct Report: Equatable, Sendable {
            public var status: String
            public var firstDivergentStage: String?
            public var detail: String?
            public var warnings: [String]
        }

        public static func diff(reference: Snapshot, candidate: Snapshot, crossArch: Bool = false) -> Report {
            var warnings: [String] = []

            // Stage 1: PCM
            if reference.pcm.count != candidate.pcm.count {
                return Report(status: "diverged", firstDivergentStage: "PCM",
                              detail: "PCM length mismatch: \(reference.pcm.count) != \(candidate.pcm.count)", warnings: warnings)
            }
            for i in 0..<reference.pcm.count {
                let delta = abs(reference.pcm[i] - candidate.pcm[i])
                if delta > pcmTolerance {
                    return Report(status: "diverged", firstDivergentStage: "PCM",
                                  detail: "PCM sample[\(i)] delta \(delta) > \(pcmTolerance)", warnings: warnings)
                }
            }

            // Stage 2: VAD
            if reference.vadSpans.count != candidate.vadSpans.count {
                return Report(status: "diverged", firstDivergentStage: "VAD",
                              detail: "VAD span count mismatch: \(reference.vadSpans.count) != \(candidate.vadSpans.count)", warnings: warnings)
            }
            for (i, (ref, cand)) in zip(reference.vadSpans, candidate.vadSpans).enumerated() {
                let dStart = abs(ref.startSample - cand.startSample)
                let dEnd = abs(ref.endSample - cand.endSample)
                if crossArch {
                    if ref.reason != cand.reason || dStart > crossArchVadFrameSamples || dEnd > crossArchVadFrameSamples {
                        return Report(status: "diverged", firstDivergentStage: "VAD",
                                      detail: "VAD span[\(i)] diverged beyond 1 frame: \(ref) vs \(cand)", warnings: warnings)
                    }
                    if dStart > 0 || dEnd > 0 {
                        warnings.append("VAD[\(i)]: cross-arch 1-frame shift (\(dStart), \(dEnd))")
                    }
                } else if ref != cand {
                    return Report(status: "diverged", firstDivergentStage: "VAD",
                                  detail: "VAD span[\(i)] mismatch: \(ref) vs \(cand)", warnings: warnings)
                }
            }

            // Stage 3: rawDecode
            if reference.rawWords.count != candidate.rawWords.count {
                return Report(status: "diverged", firstDivergentStage: "rawDecode",
                              detail: "rawDecode word count mismatch: \(reference.rawWords.count) != \(candidate.rawWords.count)", warnings: warnings)
            }
            for (i, (ref, cand)) in zip(reference.rawWords, candidate.rawWords).enumerated() {
                if ref.text != cand.text {
                    return Report(status: "diverged", firstDivergentStage: "rawDecode",
                                  detail: "rawDecode[\(i)] text mismatch: \(ref.text) vs \(cand.text)", warnings: warnings)
                }
                let dStart = abs(ref.startMs - cand.startMs)
                let dEnd = abs(ref.endMs - cand.endMs)
                if crossArch {
                    if dStart > crossArchRawMsTolerance || dEnd > crossArchRawMsTolerance {
                        return Report(status: "diverged", firstDivergentStage: "rawDecode",
                                      detail: "rawDecode[\(i)] timing delta (\(dStart)ms, \(dEnd)ms) > \(crossArchRawMsTolerance)ms", warnings: warnings)
                    }
                    if dStart > 0 || dEnd > 0 {
                        warnings.append("rawDecode[\(i)]: cross-arch timestamp delta (\(dStart)ms, \(dEnd)ms)")
                    }
                } else if dStart != 0 || dEnd != 0 {
                    return Report(status: "diverged", firstDivergentStage: "rawDecode",
                                  detail: "rawDecode[\(i)] timing mismatch: \(ref) vs \(cand)", warnings: warnings)
                }
            }

            // Stage 4: placement
            if reference.placedWords != candidate.placedWords {
                return Report(status: "diverged", firstDivergentStage: "placement",
                              detail: "placedWords mismatch", warnings: warnings)
            }

            // Stage 5: label
            if reference.language != candidate.language {
                return Report(status: "diverged", firstDivergentStage: "label",
                              detail: "language mismatch: \(reference.language) vs \(candidate.language)", warnings: warnings)
            }

            // Stage 6: formatting
            if reference.formattedWords != candidate.formattedWords
                || reference.recognitionProfile != candidate.recognitionProfile {
                return Report(status: "diverged", firstDivergentStage: "formatting",
                              detail: "formatting or recognitionProfile mismatch", warnings: warnings)
            }

            return Report(status: "ok", firstDivergentStage: nil, detail: nil, warnings: warnings)
        }
    }
}

extension CohereLanguage {
    /// Filters and splits emitted word texts into valid `lid.176.ftz` tokens (`TRANSCRIPTION-PARITY.md` §4.2).
    public static func tokenize(_ wordTexts: [String]) -> [String] {
        var tokens: [String] = []
        tokens.reserveCapacity(wordTexts.count)
        for text in wordTexts {
            for rawToken in text.split(whereSeparator: \.isWhitespace) {
                let token = String(rawToken)
                if token.unicodeScalars.count > maxTokenScalars
                    || token.hasPrefix("__label__")
                    || token == "</s>" {
                    continue
                }
                tokens.append(token)
            }
        }
        return tokens
    }

    /// Groups tokens into disjoint 32-token blocks plus a final remainder block iff its length is `>= 4`.
    public static func blocks(from tokens: [String]) -> [[String]] {
        var result: [[String]] = []
        var offset = 0
        while offset < tokens.count {
            let end = min(tokens.count, offset + blockSize)
            let count = end - offset
            if count == blockSize || count >= minimumRemainder {
                result.append(Array(tokens[offset..<end]))
            }
            offset = end
        }
        return result
    }

    /// Aggregates per-track block predictions under the asset integrity and `>= 0.8` unanimity rules.
    public static func aggregate(
        assetAvailable: Bool,
        assetSha256: String,
        trackBlockPredictions: [[(label: String, probability: Double)]]
    ) -> String {
        guard assetAvailable, assetSha256 == pinnedModelSHA256 else { return "und" }
        var confident: Set<String> = []
        for track in trackBlockPredictions {
            for pred in track where pred.probability >= confidenceThreshold {
                confident.insert(pred.label)
                if confident.count > 1 { return "und" }
            }
        }
        return confident.count == 1 ? confident.first! : "und"
    }
}
