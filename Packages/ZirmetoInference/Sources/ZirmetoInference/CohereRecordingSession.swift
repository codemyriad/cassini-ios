import Foundation
import Synchronization
import ZirmetoCore
import ZirmetoEngine
import ZirmetoNotebook
import ZirmetoWhistle

/// One pass over a growing CAF. The only persisted state is completed raw recognition keyed on exact audio.
/// A new pass replays the cheap detector from frame zero, including after repair, pause or a route change.
/// There is deliberately no persisted cursor, final placement, draft label or open tail to trust.
final class CohereRecordingSession {
    private var resampler: WhistleResampler
    private let probability: ([Float]) throws -> Float
    private var gate = WhistleSpeechGate()
    private var retained: [Float] = []
    private var base = 0
    private let cache: any CohereRawCaching
    private let modelIdentity: String
    private let transcriptStyle: TranscriptStyle
    private let makeDecoder: () throws -> any CohereDecoding
    private var decoder: (any CohereDecoding)?
    private(set) var hasDecoded = false

    init(rate: Int, probability: @escaping ([Float]) throws -> Float, cache: any CohereRawCaching,
         modelIdentity: String, transcriptStyle: TranscriptStyle = .clean,
         makeDecoder: @escaping () throws -> any CohereDecoding) throws {
        resampler = try WhistleResampler(rate: rate)
        self.probability = probability
        self.cache = cache
        self.modelIdentity = modelIdentity
        self.transcriptStyle = transcriptStyle
        self.makeDecoder = makeDecoder
    }

    var loaded: Bool { decoder != nil }

    /// Return only newly closed words. Neither temporary lack of input nor teardown flushes the gate or FIR.
    func consume(_ frames: [Float], check: (Bool) throws -> Void) throws -> [DraftWord] {
        try check(loaded)
        let pcm = resampler.feed(frames, final: false)
        guard pcm.allSatisfy(\.isFinite) else { throw TranscriptionError.failed(.audio) }
        retained.append(contentsOf: pcm)
        let spans = try gate.feed(pcm) { samples in
            try check(loaded)
            return try probability(samples)
        }
        var added: [DraftWord] = []
        for boundary in spans {
            try check(loaded)
            let first = boundary.startSample - base
            let last = boundary.endSample - base
            guard first >= 0, last > first, last <= retained.count, last - first <= 240_128 else {
                throw TranscriptionError.failed(.audio)
            }
            // Silero applies the high-pass only to its own input. Decode the pristine FIR samples.
            let slice = Array(retained[first..<last])
            // Until the first closed phrase there is no need to open a model.
            // Never assume a Metal preference means Metal actually loaded.
            if decoder == nil {
                try check(false)
                decoder = try makeDecoder()
            }
            try check(true)
            guard let decoder else { throw JobFailure.model }
            let identity = CohereTranscriber.cacheIdentity(modelIdentity, decoder: decoder)
            let key = CohereRawCacheKey(modelIdentity: identity, transcriptStyle: transcriptStyle, pcm: slice)
            let raw: CohereRecognizedWords
            if let cached = cache.get(key), CohereRawCache.isValid(cached, key: key) {
                raw = cached
            } else {
                try check(true)
                raw = try decoder.decode(slice, language: nil)
                hasDecoded = true
                try check(true)
                guard CohereRawCache.isValid(raw, key: key) else { continue }
                cache.set(raw, for: key)
            }
            let span = CohereFinal.Span(startSample: boundary.startSample, endSample: boundary.endSample, reason: boundary.reason)
            let words = CohereFinal.placeWords(raw: raw, segment: span, sampleCount: slice.count)
            added.append(contentsOf: words.map { DraftWord(speaker: "", startMs: $0.startMs, endMs: $0.endMs, text: $0.text) })
        }
        let discard = gate.retainedStart - base
        guard discard >= 0, discard <= retained.count else { throw TranscriptionError.failed(.audio) }
        retained.removeFirst(discard)
        base += discard
        // Maximum span, one partial detector frame and the gate's preroll.
        guard retained.count <= 240_128 + 512 + 5_120 else { throw TranscriptionError.failed(.audio) }
        return added
    }
}

/// The native detector, decoder and their destruction stay on one utility thread. Cancellation only sets a
/// flag and wakes the reader, so capture never needs to take this lock or wait for a decoder on its thread.
final class CohereRecordingWorker: Sendable {
    private let session = Mutex<CohereRecordingSession?>(nil)

    func consume(_ frames: [Float], start: @escaping @Sendable () throws -> CohereRecordingSession,
                 check: @escaping @Sendable (Bool) throws -> Void) async throws -> (words: [DraftWord], loaded: Bool, decoded: Bool) {
        try await InferenceThread.recording.run { [self] in
            try session.withLock { state in
                if state == nil {
                    try check(false)
                    state = try start()
                }
                guard let state else { throw JobFailure.model }
                return (try state.consume(frames, check: check), state.loaded, state.hasDecoded)
            }
        }
    }

    func close() async {
        _ = try? await InferenceThread.recording.run { [self] in session.withLock { $0 = nil } }
    }
}
