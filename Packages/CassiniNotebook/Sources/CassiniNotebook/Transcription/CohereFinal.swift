import CassiniCore
import CryptoKit
import Foundation
import Synchronization

/// Approved Cohere final transcription profile (`docs/cohere-final.md`, D-1351).
///
/// - `vadFinalV1` (`"cohere-vad-final-v1"`): GNOME default — keep the original SpeechGate spans and apply offline
///   final-text language labeling without extra context inference.
/// - `contextFinalV1` (`"cohere-final-v1"`): selectable context profile — greedily join short neighboring spans within
///   bounded gap/total/presence/ownership limits, decode once, validate, and fall back to original spans on rejection.
public enum CohereFinalProfile: String, CaseIterable, Codable, Hashable, Sendable {
    case vadFinalV1 = "cohere-vad-final-v1"
    case contextFinalV1 = "cohere-final-v1"

    /// Default shipping profile (`cohere-vad-final-v1`).
    public static let `default`: CohereFinalProfile = .vadFinalV1
    /// Opt-in selectable context profile (`cohere-final-v1`).
    public static let selectable: CohereFinalProfile = .contextFinalV1

    /// Parses a profile name (such as from `UserDefaults` or `CASSINI_COHERE_FINAL_PROFILE`), returning `nil` for
    /// unknown values.
    public static func parse(_ raw: String?) -> CohereFinalProfile? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return CohereFinalProfile(rawValue: trimmed)
    }
}

/// Deterministic Cohere final transcription policy (`docs/cohere-final.md`, `cohere_final.py`).
/// All span decisions use integer 16 kHz sample arithmetic with no live/session state or wall-clock budgets.
public enum CohereFinal {
    public static let rate: Int = 16_000
    /// At least one adjacent span must be <= 4 s (64,000 samples, inclusive) to join.
    public static let shortSamples: Int = 64_000
    /// Maximum bounding interval of a joined group: 24 s (384,000 samples, inclusive).
    public static let capSamples: Int = 384_000
    /// Maximum uncovered gap between neighboring spans: 1.5 s (24,000 samples, inclusive).
    public static let gapSamples: Int = 24_000
    /// Segment reason emitted for an accepted joined context group.
    public static let joinedReason: String = "cohereContextV1"
    /// Maximum accepted word records per second on a joined candidate.
    public static let maxWordsPerSecond: Int64 = 8

    /// One half-open `[startSample, endSample)` 16 kHz speech span on a track.
    public struct Span: Codable, Hashable, Sendable {
        public var startSample: Int
        public var endSample: Int
        public var reason: String

        public init(startSample: Int, endSample: Int, reason: String = "silence") {
            self.startSample = startSample
            self.endSample = endSample
            self.reason = reason
        }
    }

    /// One half-open session-clock ownership window `[startMs, endMs)` where `endMs == nil` means open-ended.
    public struct OwnershipWindow: Codable, Hashable, Sendable {
        public var startMs: Double
        public var endMs: Double?

        public init(startMs: Double, endMs: Double?) {
            self.startMs = startMs
            self.endMs = endMs
        }
    }

    /// Per-track boundaries preserved during context grouping.
    public struct TrackMetadata: Hashable, Sendable {
        public var ownershipWindows: [OwnershipWindow]?
        /// Merged, sorted half-open 16 kHz `[start, end)` presence ranges in track sample coordinates.
        public var presence: [Range<Int>]?
        /// Number of physical source files/spans backing this track (`> 1` prevents cross-segment joining).
        public var physicalSpanCount: Int
        /// True when any physical sub-span carries its own ownership mask (prevents cross-segment joining).
        public var hasPhysicalSpanOwnershipMasks: Bool

        public init(ownershipWindows: [OwnershipWindow]? = nil,
                    presence: [Range<Int>]? = nil,
                    physicalSpanCount: Int = 0,
                    hasPhysicalSpanOwnershipMasks: Bool = false) {
            self.ownershipWindows = ownershipWindows
            self.presence = presence
            self.physicalSpanCount = physicalSpanCount
            self.hasPhysicalSpanOwnershipMasks = hasPhysicalSpanOwnershipMasks
        }
    }

    /// Exact port of GNOME `source_ownership.FrameMask` for ownership-window continuity checks.
    public struct FrameMask: Sendable {
        private let ranges: [(start: Int64, end: Int64?)]?

        public init(intervals: [OwnershipWindow]?, rate: Int = CohereFinal.rate, offsetMs: Double = 0) throws {
            guard let intervals else {
                self.ranges = nil
                return
            }
            guard intervals.count <= 1001 else {
                throw JobFailure.timings
            }
            let offsetDec = Self.decimal(offsetMs)
            let rateDec = Decimal(rate)
            let thousand = Decimal(1000)
            var built: [(start: Int64, end: Int64?)] = []
            built.reserveCapacity(intervals.count)
            var previous: Double = 0
            var previousOpen = false
            for interval in intervals {
                guard interval.startMs.isFinite, !previousOpen, interval.startMs >= previous else {
                    throw JobFailure.timings
                }
                if let right = interval.endMs {
                    guard right.isFinite, right > interval.startMs else { throw JobFailure.timings }
                }
                let first = Self.ceilInt64((Self.decimal(interval.startMs) - offsetDec) * rateDec / thousand)
                let end: Int64?
                if let right = interval.endMs {
                    end = Self.ceilInt64((Self.decimal(right) - offsetDec) * rateDec / thousand)
                    previous = right
                } else {
                    end = nil
                    previousOpen = true
                }
                built.append((start: first, end: end))
            }
            self.ranges = built
        }

        public func sections(first: Int64, count: Int64) -> [(Int64, Int64)] {
            guard let ranges else { return [(0, count)] }
            var result: [(Int64, Int64)] = []
            // Binary search for first range whose end > first (bisect_right on ends).
            var low = 0
            var high = ranges.count
            while low < high {
                let mid = (low + high) / 2
                if let end = ranges[mid].end, end <= first {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            let limit = first + count
            for idx in low..<ranges.count {
                let (begin, end) = ranges[idx]
                if begin >= limit { break }
                let left = max(first, begin)
                let right = end.map { min(limit, $0) } ?? limit
                if right > left {
                    result.append((left - first, right - first))
                }
            }
            return result
        }

        public func coversEntirely(first: Int64, count: Int64) -> Bool {
            let secs = sections(first: first, count: count)
            return secs.count == 1 && secs[0].0 == 0 && secs[0].1 == count
        }

        private static func decimal(_ value: Double) -> Decimal {
            Decimal(string: String(value)) ?? Decimal(value)
        }

        private static func ceilInt64(_ value: Decimal) -> Int64 {
            var input = value
            var rounded = Decimal()
            NSDecimalRound(&rounded, &input, 0, .up)
            return NSDecimalNumber(decimal: rounded).int64Value
        }
    }

    /// D55: session frame at `rate` of a track starting at `offsetMs`, rounded half away from zero in binary64.
    public static func frame(offsetMs: Double, rate: Int = CohereFinal.rate) -> Int64 {
        precondition(offsetMs.isFinite, "A track offset must be a finite number of milliseconds")
        let x = offsetMs * Double(rate) / 1000.0
        precondition(x.isFinite, "Track offset overflow")
        return Int64(x.rounded(.toNearestOrAwayFromZero))
    }

    /// D55: session ms of a track's 16 kHz sample index, flooring toward negative infinity so a word never precedes its audio.
    public static func wordMs(offsetMs: Double, sample: Int) -> Int64 {
        let num = (frame(offsetMs: offsetMs, rate: rate) + Int64(sample)) * 1000
        return floorDiv(num, Int64(rate))
    }

    private static func floorDiv(_ a: Int64, _ b: Int64) -> Int64 {
        precondition(b > 0)
        if a >= 0 { return a / b }
        return -((-a + b - 1) / b)
    }

    /// Partition one track's VAD spans into context groups (`cohere_final.groups`). Never widens a singleton.
    public static func groups(spans: [Span], track: TrackMetadata = .init(), offsetMs: Double = 0) -> [[Span]] {
        let presence = track.presence
        let starts = presence?.map(\.lowerBound) ?? []
        let placedOffsetMs = Double(frame(offsetMs: offsetMs, rate: rate)) / 16.0
        let mask = try? FrameMask(intervals: track.ownershipWindows, rate: rate, offsetMs: placedOffsetMs)
        let discontinuousSource = track.physicalSpanCount > 1 || track.hasPhysicalSpanOwnershipMasks

        var result: [[Span]] = []
        var group: [Span] = []

        for span in spans {
            let a = span.startSample
            let b = span.endSample
            if let firstSpan = group.first, let lastSpan = group.last {
                let first = firstSpan.startSample
                let prev = lastSpan.endSample
                let prevLen = prev - lastSpan.startSample
                let curLen = b - a
                let gap = a - prev

                var presenceBreak = false
                if let presence {
                    let i = bisectRight(starts, first) - 1
                    if i < 0 || presence[i].upperBound < b {
                        presenceBreak = true
                    }
                }
                let ownershipBreak: Bool
                if let mask {
                    ownershipBreak = !mask.coversEntirely(first: Int64(first), count: Int64(b - first))
                } else {
                    ownershipBreak = track.ownershipWindows != nil
                }

                if discontinuousSource
                    || gap < 0 || gap > gapSamples
                    || b - first > capSamples
                    || min(prevLen, curLen) > shortSamples
                    || presenceBreak
                    || ownershipBreak {
                    result.append(group)
                    group = []
                }
            }
            group.append(span)
        }
        if !group.isEmpty {
            result.append(group)
        }
        return result
    }

    /// Places and clamps raw segment-relative Cohere words onto the session clock (D55/G11, `speech_pipeline.place_words`).
    public static func placeWords(raw: CohereRecognizedWords,
                                  segment: Span,
                                  sampleCount: Int,
                                  offsetMs: Double = 0,
                                  audioEndMs: Int64? = nil,
                                  speaker: String = "") -> [Word] {
        let base = wordMs(offsetMs: offsetMs, sample: segment.startSample)
        let floorStart = max(Int64(0), base)
        let lastSample = min(segment.endSample, segment.startSample + sampleCount)
        var end = base + floorDiv(Int64(lastSample - segment.startSample) * 1000, Int64(rate))
        if let audioEndMs {
            end = min(end, audioEndMs)
        }
        var out: [Word] = []
        out.reserveCapacity(raw.words.count)
        for entry in raw.words {
            let trimmed = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            let start = min(end, max(floorStart, base + entry.startMs))
            let wordEnd = max(start, min(end, base + entry.endMs))
            out.append(Word(speaker, start, wordEnd, trimmed))
        }
        return out
    }

    /// D63 #3: keeps only words whose midpoint (`8 * (startMs + endMs)`) falls inside one of `sessionPresence`'s
    /// half-open 16 kHz session sample ranges. `nil` keeps every word.
    public static func presentWords(_ words: [Word], sessionPresence: [Range<Int64>]?) -> [Word] {
        guard let sessionPresence else { return words }
        let starts = sessionPresence.map(\.lowerBound)
        var kept: [Word] = []
        kept.reserveCapacity(words.count)
        for word in words {
            let middle = 8 * (word.startMs + word.endMs)
            let idx = bisectRight(starts, middle) - 1
            if idx >= 0 && middle < sessionPresence[idx].upperBound {
                kept.append(word)
            }
        }
        return kept
    }

    /// Rejects empty, excessively dense (> 8 words/s), newly gap-centered, or periodic-looping joined output
    /// (`cohere_final.accept`).
    public static func accept(words: [Word], parts: [Span], offsetMs: Double = 0) -> Bool {
        guard let firstPart = parts.first, let lastPart = parts.last else { return false }
        let duration = Int64(lastPart.endSample - firstPart.startSample)
        guard duration > 0, !words.isEmpty, Int64(words.count) * Int64(rate) <= maxWordsPerSecond * duration else {
            return false
        }
        let origin = frame(offsetMs: offsetMs, rate: rate)
        var gaps: [(Int64, Int64)] = []
        if parts.count > 1 {
            gaps.reserveCapacity(parts.count - 1)
            for i in 0..<(parts.count - 1) {
                gaps.append((Int64(parts[i].endSample), Int64(parts[i + 1].startSample)))
            }
        }
        var tokens: [String] = []
        tokens.reserveCapacity(words.count)
        for word in words {
            let mid = 8 * (word.startMs + word.endMs) - origin
            for (a, b) in gaps {
                if a <= mid && mid < b {
                    return false
                }
            }
            tokens.append(word.text)
        }
        for width in 1...4 {
            let threshold = max(8, 4 * width)
            guard tokens.count >= threshold else { continue }
            var run = width
            for i in width..<tokens.count {
                run = tokens[i] == tokens[i - width] ? (run + 1) : width
                if run >= threshold {
                    return false
                }
            }
        }
        return true
    }

    /// D47 quote pairing over consecutive speaker runs (`transcript.normalize_quote_items`,
    /// `TRANSCRIPTION-PARITY.md` §4.3). Drops any item whose text becomes empty or whitespace-only
    /// after removing an unpaired orphan `"`.
    public static func normalizeQuotes(_ words: [Word]) -> [Word] {
        guard !words.isEmpty else { return [] }
        var result: [Word] = []
        result.reserveCapacity(words.count)
        var first = 0
        for end in 1...words.count {
            if end == words.count || words[end].speaker != words[first].speaker {
                let texts = words[first..<end].map(\.text)
                let quoted = quoteItems(texts)
                for (offset, value) in quoted.enumerated() {
                    guard !value.isEmpty else { continue }
                    let old = words[first + offset]
                    result.append(Word(old.speaker, old.startMs, old.endMs, value))
                }
                first = end
            }
        }
        return result
    }

    /// D47 / D38.5 write-time straight-quote pairing across consecutive speaker runs of `TranscriptSegment`s.
    /// Runs after speaker attribution and merges for all recognizers (Whistle, Parakeet, Cohere).
    public static func normalizeQuotes(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
        guard !segments.isEmpty else { return [] }
        var result: [TranscriptSegment] = []
        result.reserveCapacity(segments.count)
        var first = 0
        for end in 1...segments.count {
            let speakerKey = segments[first].speakerID ?? ""
            if end == segments.count || (segments[end].speakerID ?? "") != speakerKey {
                let run = segments[first..<end]
                let hasStraightQuote = run.contains { seg in
                    seg.words.isEmpty ? seg.text.contains("\"") : seg.words.contains { $0.text.contains("\"") }
                }
                if !hasStraightQuote {
                    result.append(contentsOf: run)
                } else {
                    var flatTexts: [String] = []
                    for seg in run {
                        if seg.words.isEmpty {
                            flatTexts.append(seg.text)
                        } else {
                            flatTexts.append(contentsOf: seg.words.map(\.text))
                        }
                    }
                    let quoted = quoteItems(flatTexts)
                    var cursor = 0
                    for seg in run {
                        var updated = seg
                        if seg.words.isEmpty {
                            let text = quoted[cursor]
                            cursor += 1
                            guard !text.isEmpty else { continue }
                            updated.text = text
                            result.append(updated)
                        } else {
                            let segQuoted = Array(quoted[cursor..<(cursor + seg.words.count)])
                            cursor += seg.words.count
                            var newWords: [TimedWord] = []
                            newWords.reserveCapacity(seg.words.count)
                            var changed = false
                            for (w, text) in zip(seg.words, segQuoted) {
                                if text.isEmpty {
                                    changed = true
                                    continue
                                }
                                if text != w.text { changed = true }
                                var copy = w
                                copy.text = text
                                newWords.append(copy)
                            }
                            guard !newWords.isEmpty else { continue }
                            if changed {
                                updated.words = newWords
                                updated.text = Self.rebuildSegmentText(
                                    originalText: seg.text,
                                    originalWords: seg.words,
                                    quotedTexts: segQuoted,
                                    survivingWords: newWords
                                )
                            }
                            result.append(updated)
                        }
                    }
                }
                first = end
            }
        }
        return result
    }

    /// Rebuilds a segment's display text preserving exact original separators from `originalText`
    /// (so standalone punctuation atoms like `["\"Hello", " world", "!\""]` stay `"“Hello world!”"`).
    private static func rebuildSegmentText(
        originalText: String,
        originalWords: [TimedWord],
        quotedTexts: [String],
        survivingWords: [TimedWord]
    ) -> String {
        var searchStart = originalText.startIndex
        var spans: [Range<String.Index>] = []
        spans.reserveCapacity(originalWords.count)
        for word in originalWords {
            guard let range = originalText.range(of: word.text, range: searchStart..<originalText.endIndex) else {
                return joinSegmentWords(survivingWords)
            }
            spans.append(range)
            searchStart = range.upperBound
        }
        var out = ""
        var lastKeptIndex: Int?
        for i in originalWords.indices {
            let replacement = quotedTexts[i]
            guard !replacement.isEmpty else { continue }
            if let prev = lastKeptIndex {
                let sepStart = spans[prev].upperBound
                let sepEnd = spans[i].lowerBound
                // When words between `prev` and `i` were dropped (orphan quotes), preserve at most one space if needed.
                if prev + 1 == i {
                    out.append(contentsOf: originalText[sepStart..<sepEnd])
                } else if !replacement.first!.isWhitespace && out.last?.isWhitespace != true {
                    out.append(" ")
                }
            } else {
                out.append(contentsOf: originalText[originalText.startIndex..<spans[0].lowerBound])
            }
            out.append(contentsOf: replacement)
            lastKeptIndex = i
        }
        if lastKeptIndex != nil {
            out.append(contentsOf: originalText[spans[originalWords.count - 1].upperBound..<originalText.endIndex])
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Fallback word joiner without doubling spaces on Apple Speech's leading-whitespace words.
    private static func joinSegmentWords(_ words: [TimedWord]) -> String {
        var out = ""
        for word in words {
            if out.isEmpty {
                out.append(contentsOf: word.text)
            } else if word.text.first?.isWhitespace == true || out.last?.isWhitespace == true {
                out.append(contentsOf: word.text)
            } else {
                out.append(" ")
                out.append(contentsOf: word.text)
            }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func quoteItems(_ texts: [String]) -> [String] {
        var remaining = 0
        for value in texts {
            for ch in value where ch == "\"" { remaining += 1 }
        }
        guard remaining > 0 else { return texts }
        var opening = true
        var result: [String] = []
        result.reserveCapacity(texts.count)
        for value in texts {
            var chars: [Character] = []
            chars.reserveCapacity(value.count)
            var dropped = false
            for ch in value {
                if ch == "\"" {
                    if remaining > 1 || !opening {
                        chars.append(opening ? "\u{201C}" : "\u{201D}")
                        opening.toggle()
                    } else {
                        dropped = true
                    }
                    remaining -= 1
                } else {
                    chars.append(ch)
                }
            }
            let joined = String(chars)
            if dropped && joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                result.append("")
            } else {
                result.append(joined)
            }
        }
        return result
    }

    /// Stable session-time and track-order sort (`(startMs, trackOrder)`), preserving intra-track order on ties.
    public static func canonicalOrder(_ entries: [(trackOrder: Int, word: Word)]) -> [Word] {
        entries.enumerated().sorted { lhs, rhs in
            if lhs.element.word.startMs != rhs.element.word.startMs {
                return lhs.element.word.startMs < rhs.element.word.startMs
            }
            if lhs.element.trackOrder != rhs.element.trackOrder {
                return lhs.element.trackOrder < rhs.element.trackOrder
            }
            return lhs.offset < rhs.offset
        }.map(\.element.word)
    }

    /// Computes the little-endian IEEE float32 SHA-256 hex digest of a 16 kHz PCM slice, matching NumPy `<f4` bytes.
    public static func pcmSHA256(_ samples: [Float]) -> String {
        var hasher = SHA256()
        samples.withUnsafeBytes { raw in
            hasher.update(bufferPointer: raw)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func bisectRight<T: Comparable>(_ values: [T], _ target: T) -> Int {
        var low = 0
        var high = values.count
        while low < high {
            let mid = (low + high) / 2
            if values[mid] <= target {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }
}

/// Key for raw PCM-level Cohere recognition cache entries: exact model/runtime identity (including weight SHA-256),
/// PCM SHA-256, and sample count.
public struct CohereRawCacheKey: Codable, Hashable, Sendable {
    public var modelIdentity: String
    public var pcmSha256: String
    public var sampleCount: Int

    public init(modelIdentity: String, pcmSha256: String, sampleCount: Int) {
        self.modelIdentity = modelIdentity
        self.pcmSha256 = pcmSha256
        self.sampleCount = sampleCount
    }
}

/// Raw PCM-keyed recognition cache. A hit replaces ONLY the native decoder call; placement, presence filtering,
/// acceptance/rejection, fallback, and language labeling always run identically on hits and misses.
public protocol CohereRawCaching: Sendable {
    func get(_ key: CohereRawCacheKey) -> CohereRecognizedWords?
    func set(_ value: CohereRecognizedWords, for key: CohereRawCacheKey)
}

/// Validated thread-safe in-memory raw cache for Cohere segments. Rejects corrupt or invalid entries on read/write.
public final class CohereRawCache: CohereRawCaching, @unchecked Sendable {
    private let entries: Mutex<[CohereRawCacheKey: CohereRecognizedWords]>

    public init(entries: [CohereRawCacheKey: CohereRecognizedWords] = [:]) {
        var valid: [CohereRawCacheKey: CohereRecognizedWords] = [:]
        for (k, v) in entries where Self.isValid(v, key: k) {
            valid[k] = v
        }
        self.entries = Mutex(valid)
    }

    public func get(_ key: CohereRawCacheKey) -> CohereRecognizedWords? {
        guard !key.modelIdentity.isEmpty, key.pcmSha256.count == 64, key.sampleCount > 0 else { return nil }
        guard let value = entries.withLock({ $0[key] }), Self.isValid(value, key: key) else { return nil }
        return value
    }

    public func set(_ value: CohereRecognizedWords, for key: CohereRawCacheKey) {
        guard Self.isValid(value, key: key) else { return }
        entries.withLock { $0[key] = value }
    }

    public static func isValid(_ value: CohereRecognizedWords, key: CohereRawCacheKey) -> Bool {
        guard !key.modelIdentity.isEmpty, key.pcmSha256.count == 64, key.sampleCount > 0 else { return false }
        for word in value.words {
            if word.startMs < 0 || word.endMs < word.startMs { return false }
        }
        let hasText = !value.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if hasText && value.words.isEmpty { return false }
        return true
    }
}

/// Disk-persisted append-only JSONL raw recognition cache stored inside a note's `work/` directory so paused or
/// background-expired Cohere runs resume without re-decoding completed spans, even across app/adapter recreation.
/// Each `set` appends one newline-delimited JSON record in O(1) without re-reading the file (O(N) total writes for
/// long recordings). Corrupt or truncated lines and mismatched model/PCM keys are skipped on load so cold output
/// remains authoritative. Creating `work/` uses `withIntermediateDirectories: false` (matching `CheckpointFiles.save`)
/// so an in-flight decode never resurrects a deleted note directory.
public final class CohereDiskRawCache: CohereRawCaching, @unchecked Sendable {
    private struct StoredLine: Codable {
        static let currentVersion = 1
        var version: Int = currentVersion
        var key: CohereRawCacheKey
        var value: CohereRecognizedWords
    }

    public let fileURL: URL
    private let cache: CohereRawCache
    private let writeLock = Mutex<Void>(())

    public init(fileURL: URL) {
        self.fileURL = fileURL
        var loaded: [CohereRawCacheKey: CohereRecognizedWords] = [:]
        if let data = try? Data(contentsOf: fileURL) {
            let decoder = JSONDecoder()
            let newline = UInt8(ascii: "\n")
            var start = data.startIndex
            while start < data.endIndex {
                let end = data[start...].firstIndex(of: newline) ?? data.endIndex
                if end > start {
                    let line = data[start..<end]
                    if let record = try? decoder.decode(StoredLine.self, from: line),
                       record.version == StoredLine.currentVersion,
                       CohereRawCache.isValid(record.value, key: record.key) {
                        loaded[record.key] = record.value
                    }
                }
                start = end < data.endIndex ? data.index(after: end) : data.endIndex
            }
        }
        self.cache = CohereRawCache(entries: loaded)
    }

    public func get(_ key: CohereRawCacheKey) -> CohereRecognizedWords? {
        cache.get(key)
    }

    public func set(_ value: CohereRecognizedWords, for key: CohereRawCacheKey) {
        guard CohereRawCache.isValid(value, key: key) else { return }
        cache.set(value, for: key)
        append(key: key, value: value)
    }

    private func append(key: CohereRawCacheKey, value: CohereRecognizedWords) {
        writeLock.withLock { _ in
            let dir = fileURL.deletingLastPathComponent()
            let fm = FileManager.default
            if !fm.fileExists(atPath: dir.path) {
                do {
                    try fm.createDirectory(at: dir, withIntermediateDirectories: false)
                } catch {
                    return
                }
            }
            guard var encoded = try? JSONEncoder().encode(StoredLine(key: key, value: value)) else { return }
            encoded.append(UInt8(ascii: "\n"))
            if !fm.fileExists(atPath: fileURL.path) {
                guard fm.createFile(atPath: fileURL.path, contents: nil) else { return }
            }
            guard let handle = try? FileHandle(forUpdating: fileURL) else { return }
            defer { try? handle.close() }
            do {
                let endOffset = try handle.seekToEnd()
                if endOffset > 0 {
                    try handle.seek(toOffset: endOffset - 1)
                    let lastByte = try handle.read(upToCount: 1)
                    try handle.seek(toOffset: endOffset)
                    if lastByte?.first != UInt8(ascii: "\n") {
                        var prefixed = Data([UInt8(ascii: "\n")])
                        prefixed.append(encoded)
                        encoded = prefixed
                    }
                }
                try handle.write(contentsOf: encoded)
            } catch {
                // Best-effort cache write; cold decode remains authoritative.
            }
        }
    }
}
