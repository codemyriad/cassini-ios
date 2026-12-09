import AVFoundation
import CassiniCore
import CassiniEngine
import CassiniNotebook
import CassiniWhistle
import Foundation

/// Pure orchestration of the approved Cohere final transcription contract (`docs/cohere-final.md`, D-1351).
/// Operates on canonical 16 kHz mono float32 PCM tracks with per-track Silero/SpeechGate segmentation,
/// optional bounded context joining (`cohere-final-v1`), exact rejection/fallback/placement/ordering rules,
/// raw PCM-keyed caching, and offline `lid.176.ftz` final-text language labeling.
public enum CohereFinalPipeline {
    public struct TrackInput: Sendable {
        public var id: String
        public var speaker: String
        public var pcm16k: [Float]
        public var offsetMs: Double
        public var metadata: CohereFinal.TrackMetadata
        public var sessionPresence: [Range<Int64>]?
        public var audioEndMs: Int64?

        public init(id: String = "track",
                    speaker: String = "",
                    pcm16k: [Float],
                    offsetMs: Double = 0,
                    metadata: CohereFinal.TrackMetadata = .init(),
                    sessionPresence: [Range<Int64>]? = nil,
                    audioEndMs: Int64? = nil) {
            self.id = id
            self.speaker = speaker
            self.pcm16k = pcm16k
            self.offsetMs = offsetMs
            self.metadata = metadata
            self.sessionPresence = sessionPresence
            self.audioEndMs = audioEndMs
        }
    }

    public struct PlannedSegment: Equatable, Sendable {
        public var trackOrder: Int
        public var startSample: Int
        public var endSample: Int
        public var reason: String

        public init(trackOrder: Int, startSample: Int, endSample: Int, reason: String) {
            self.trackOrder = trackOrder
            self.startSample = startSample
            self.endSample = endSample
            self.reason = reason
        }
    }

    public struct Output: Equatable, Sendable {
        public var words: [Word]
        public var language: String
        public var profile: CohereFinalProfile
        public var emittedSegments: [PlannedSegment]
        public var rejectedJoinCount: Int
        public var cacheHits: Int
        public var decoderCalls: Int

        public init(words: [Word],
                    language: String,
                    profile: CohereFinalProfile,
                    emittedSegments: [PlannedSegment],
                    rejectedJoinCount: Int = 0,
                    cacheHits: Int = 0,
                    decoderCalls: Int = 0) {
            self.words = words
            self.language = language
            self.profile = profile
            self.emittedSegments = emittedSegments
            self.rejectedJoinCount = rejectedJoinCount
            self.cacheHits = cacheHits
            self.decoderCalls = decoderCalls
        }
    }

    /// Runs the full deterministic Cohere final pipeline over one or more 16 kHz mono float32 tracks.
    /// Cold output is authoritative; a `rawCache` hit replaces only the `decode` call and never alters placement,
    /// presence filtering, join acceptance/rejection, fallback, or language labeling.
    public static func run(
        tracks: [TrackInput],
        profile: CohereFinalProfile,
        modelIdentity: String,
        makeVAD: () throws -> ([Float]) throws -> Float,
        decode: ([Float]) throws -> CohereRecognizedWords,
        rawCache: (any CohereRawCaching)? = nil,
        languageClassifier: @escaping @Sendable () -> CohereLanguage.Classifier? = CohereLanguage.defaultClassifier,
        checkCancellation: () throws -> Void = {},
        onProgress: (Int, Int) -> Void = { _, _ in }
    ) throws -> Output {
        var evidence = CohereLanguage.Evidence(classifier: languageClassifier)
        var allEmitted: [(trackOrder: Int, word: Word)] = []
        var emittedSegments: [PlannedSegment] = []
        var rejectedJoinCount = 0
        var cacheHits = 0
        var decoderCalls = 0

        struct TrackPlan {
            let order: Int
            let track: TrackInput
            let groups: [[CohereFinal.Span]]
        }

        // Step 1 & 2: Per-track SpeechGate spans (resetting VAD/HPF state on every track boundary) and grouping.
        var plans: [TrackPlan] = []
        plans.reserveCapacity(tracks.count)
        var totalSamplesToProcess = 0
        for (order, track) in tracks.enumerated() {
            try checkCancellation()
            let spans: [CohereFinal.Span]
            if track.pcm16k.isEmpty {
                spans = []
            } else {
                let probability = try makeVAD()
                var gate = WhistleSpeechGate()
                var rawSegments = try gate.feed(track.pcm16k, probability: probability)
                rawSegments.append(contentsOf: gate.flush())
                spans = rawSegments.map {
                    CohereFinal.Span(startSample: $0.startSample, endSample: $0.endSample, reason: $0.reason)
                }
            }

            let groups: [[CohereFinal.Span]]
            switch profile {
            case .vadFinalV1:
                groups = spans.map { [$0] }
            case .contextFinalV1:
                groups = CohereFinal.groups(spans: spans, track: track.metadata, offsetMs: track.offsetMs)
            }
            for g in groups {
                if let first = g.first, let last = g.last {
                    totalSamplesToProcess += max(0, last.endSample - first.startSample)
                }
            }
            plans.append(TrackPlan(order: order, track: track, groups: groups))
        }

        func recognizeSpan(_ track: TrackInput, _ span: CohereFinal.Span) throws -> [Word] {
            let lower = max(0, min(span.startSample, track.pcm16k.count))
            let upper = max(lower, min(span.endSample, track.pcm16k.count))
            guard upper > lower else { return [] }
            let pcm = Array(track.pcm16k[lower..<upper])
            let key = CohereRawCacheKey(
                modelIdentity: modelIdentity,
                pcmSha256: CohereFinal.pcmSHA256(pcm),
                sampleCount: pcm.count
            )
            let raw: CohereRecognizedWords
            if let cached = rawCache?.get(key) {
                raw = cached
                cacheHits += 1
            } else {
                raw = try decode(pcm)
                decoderCalls += 1
                rawCache?.set(raw, for: key)
            }
            let placed = CohereFinal.placeWords(
                raw: raw,
                segment: span,
                sampleCount: pcm.count,
                offsetMs: track.offsetMs,
                audioEndMs: track.audioEndMs,
                speaker: track.speaker
            )
            return CohereFinal.presentWords(placed, sessionPresence: track.sessionPresence)
        }

        // Step 3 & 4: Decode each planned group once; validate joined candidates; fall back to original spans on reject.
        var processedSamples = 0
        for plan in plans {
            for parts in plan.groups {
                try checkCancellation()
                guard let first = parts.first, let last = parts.last else { continue }
                if parts.count == 1 {
                    let span = first
                    let words = try recognizeSpan(plan.track, span)
                    for word in words {
                        allEmitted.append((trackOrder: plan.order, word: word))
                    }
                    evidence.add(track: plan.order, words: words)
                    emittedSegments.append(PlannedSegment(
                        trackOrder: plan.order,
                        startSample: span.startSample,
                        endSample: span.endSample,
                        reason: span.reason
                    ))
                } else {
                    let joinedSpan = CohereFinal.Span(
                        startSample: first.startSample,
                        endSample: last.endSample,
                        reason: CohereFinal.joinedReason
                    )
                    let candidateWords = try recognizeSpan(plan.track, joinedSpan)
                    if CohereFinal.accept(words: candidateWords, parts: parts, offsetMs: plan.track.offsetMs) {
                        for word in candidateWords {
                            allEmitted.append((trackOrder: plan.order, word: word))
                        }
                        evidence.add(track: plan.order, words: candidateWords)
                        emittedSegments.append(PlannedSegment(
                            trackOrder: plan.order,
                            startSample: joinedSpan.startSample,
                            endSample: joinedSpan.endSample,
                            reason: CohereFinal.joinedReason
                        ))
                    } else {
                        // Never publish a rejected candidate alongside its replacement.
                        rejectedJoinCount += 1
                        for part in parts {
                            try checkCancellation()
                            let partWords = try recognizeSpan(plan.track, part)
                            for word in partWords {
                                allEmitted.append((trackOrder: plan.order, word: word))
                            }
                            evidence.add(track: plan.order, words: partWords)
                            emittedSegments.append(PlannedSegment(
                                trackOrder: plan.order,
                                startSample: part.startSample,
                                endSample: part.endSample,
                                reason: part.reason
                            ))
                        }
                    }
                }
                processedSamples += max(0, last.endSample - first.startSample)
                onProgress(processedSamples, max(processedSamples, totalSamplesToProcess))
            }
        }

        // Step 5 & 6: Canonical session-time/track order, D47 quote normalization, offline final-text language label.
        let ordered = CohereFinal.canonicalOrder(allEmitted)
        let normalized = CohereFinal.normalizeQuotes(ordered)
        let language = evidence.finish()

        return Output(
            words: normalized,
            language: language,
            profile: profile,
            emittedSegments: emittedSegments,
            rejectedJoinCount: rejectedJoinCount,
            cacheHits: cacheHits,
            decoderCalls: decoderCalls
        )
    }
}

/// Cohere Transcribe 2 Nano Q4_K_M over `transcribe.cpp` 0.6.0 (`CohereSpeechRuntime`), matching GNOME's approved
/// `cohere-vad-final-v1` (default) and `cohere-final-v1` (selectable context) profiles (`docs/cohere-final.md`, D-1351).
///
/// Verifies the pinned GGUF weight SHA-256 (`ModelVerifier`) and pinned Silero VAD v6.3 SHA-256 (`WhistleVAD`),
/// reads canonical 16 kHz mono float32 PCM (`WhistleAudioReader` + `WhistleResampler`), runs `WhistleSpeechGate`,
/// decodes each planned span once with null language / `VERBATIM` / word timestamps, and labels emitted text offline
/// with hash-pinned `lid.176.ftz`.
public struct CohereTranscriber: Transcribing {
    public struct Models: Sendable {
        public var root: URL
        public var verifier: ModelVerifier
        public var bundle: Bundle

        public init(root: URL, verifier: ModelVerifier = .shared, bundle: Bundle = .main) {
            self.root = root
            self.verifier = verifier
            self.bundle = bundle
        }

        var speechReady: Bool { ModelCatalog.cohereNano.ready(in: root) }
        var downloadedVADReady: Bool { ModelCatalog.vad.ready(in: root) }
        var downloadedVAD: URL { URL(fileURLWithPath: ModelCatalog.vad.path(in: root, ModelCatalog.sileroVad.name)) }
        var bundledVAD: URL? {
            guard let url = bundle.resourceURL?
                .appendingPathComponent("Whistle", isDirectory: true)
                .appendingPathComponent("silero-vad-6.3.onnx"),
                  FileManager.default.fileExists(atPath: url.path) else {
                return nil
            }
            return url
        }

        var detectorReady: Bool { downloadedVADReady || bundledVAD != nil }

        var needsCheck: Bool {
            !verifier.isChecked(ModelCatalog.cohereNano, in: root)
                || (downloadedVADReady && !verifier.isChecked(ModelCatalog.vad, in: root))
        }

        func checked(cancel: CancelFlag) throws -> URL? {
            let cancelled = { cancel.isSet }
            do {
                guard try verifier.verify(ModelCatalog.cohereNano, in: root, cancelled: cancelled) else {
                    throw TranscriptionError.failed(.modelVerify)
                }
            } catch let error as TranscriptionError {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw TranscriptionError.failed(.model)
            }
            if downloadedVADReady {
                do {
                    if try verifier.verify(ModelCatalog.vad, in: root, cancelled: cancelled) {
                        return downloadedVAD
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Fall back to bundled pinned Silero VAD if available.
                }
            }
            return bundledVAD
        }
    }

    public typealias VADProbabilityFactory = @Sendable (URL) throws -> ([Float]) throws -> Float

    /// Default pinned Silero VAD v6.3 factory (`WhistleVAD`, verifies SHA-256 `f6f4407b...` + 100 Hz HPF).
    public static let defaultVADFactory: VADProbabilityFactory = { modelURL in
        let detector = try WhistleVAD(model: modelURL)
        return { frame in try detector.probability(frame) }
    }

    /// Model + runtime identity pinned by weight SHA-256 (never just display name) for raw cache keys.
    public static var modelIdentity: String {
        "\(ModelCatalog.cohereNanoProvenanceModel);transcribe.cpp@fcdf11ce"
    }

    private let models: Models
    private let runtime: CohereSpeechRuntime
    private let profile: @Sendable () -> CohereFinalProfile
    private let rawCache: (any CohereRawCaching)?
    private let vadFactory: VADProbabilityFactory
    private let languageClassifier: @Sendable () -> CohereLanguage.Classifier?
    private let availableMemory: @Sendable () -> Int64?
    private let physicalCores: @Sendable () -> Int
    private let preferMetal: Bool
    private let thread: InferenceThread
    private let nanoTime: @Sendable () -> UInt64

    public init(models: Models,
                runtime: CohereSpeechRuntime,
                profile: @escaping @Sendable () -> CohereFinalProfile = { .default },
                rawCache: (any CohereRawCaching)? = nil,
                vadFactory: @escaping VADProbabilityFactory = CohereTranscriber.defaultVADFactory,
                languageClassifier: @escaping @Sendable () -> CohereLanguage.Classifier? = CohereLanguage.defaultClassifier,
                availableMemory: @escaping @Sendable () -> Int64? = TranscriptionJob.availableMemory,
                physicalCores: @escaping @Sendable () -> Int = { ProcessInfo.processInfo.processorCount },
                preferMetal: Bool = true,
                nanoTime: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        self.init(models: models, runtime: runtime, profile: profile, rawCache: rawCache, vadFactory: vadFactory,
                  languageClassifier: languageClassifier, availableMemory: availableMemory,
                  physicalCores: physicalCores, preferMetal: preferMetal, thread: .speech, nanoTime: nanoTime)
    }

    init(models: Models,
         runtime: CohereSpeechRuntime,
         profile: @escaping @Sendable () -> CohereFinalProfile = { .default },
         rawCache: (any CohereRawCaching)? = nil,
         vadFactory: @escaping VADProbabilityFactory = CohereTranscriber.defaultVADFactory,
         languageClassifier: @escaping @Sendable () -> CohereLanguage.Classifier? = CohereLanguage.defaultClassifier,
         availableMemory: @escaping @Sendable () -> Int64?,
         physicalCores: @escaping @Sendable () -> Int,
         preferMetal: Bool = true,
         thread: InferenceThread,
         nanoTime: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        self.models = models
        self.runtime = runtime
        self.profile = profile
        self.rawCache = rawCache
        self.vadFactory = vadFactory
        self.languageClassifier = languageClassifier
        self.availableMemory = availableMemory
        self.physicalCores = physicalCores
        self.preferMetal = preferMetal
        self.thread = thread
        self.nanoTime = nanoTime
    }

    public var recognizer: SpeechRecognizer { .cohereNano }

    public func segmentation() async -> String? {
        "cohere-final:\(profile().rawValue);fir97-hpf100-silero6.3-gate"
    }

    public func assetStatus(locale: Locale) async -> ModelPartStatus { models.speechReady ? .ready : .notDownloaded }

    public func speechLanguages() async -> [SpeechLanguage] { [] }

    public func runLanguage(requested: String) async -> String? { nil }

    public func installAssets(locale: Locale, progress: @escaping @Sendable (InstallProgress) -> Void) async throws {}

    public var assetInstallBytes: Int64 { CohereNanoInstall.requiredFreeBytes(root: models.root) }

    public func transcribe(_ request: TranscriptionRequest,
                           events: @escaping @Sendable (TranscriptionEvent) -> Void) async throws -> TranscriptionResult {
        try Task.checkCancellation()
        let files = CohereFiles(root: models.root)
        guard models.speechReady, files.present() else { throw TranscriptionError.failed(.model) }
        let models = models, runtime = runtime, availableMemory = availableMemory
        let cores = physicalCores(), nanoTime = nanoTime, activeProfile = profile()
        let rawCache = rawCache, vadFactory = vadFactory, languageClassifier = languageClassifier
        let preferMetal = preferMetal
        if models.needsCheck { events(.preparingModel(.checking)) }
        let cancel = CancelFlag()
        return try await withTaskCancellationHandler {
            try await thread.run {
                let detectorURL = try models.checked(cancel: cancel)
                let run = Run(
                    files: files,
                    detectorURL: detectorURL,
                    runtime: runtime,
                    profile: activeProfile,
                    rawCache: rawCache,
                    vadFactory: vadFactory,
                    languageClassifier: languageClassifier,
                    availableMemory: availableMemory,
                    physicalCores: cores,
                    preferMetal: preferMetal,
                    nanoTime: nanoTime
                )
                return try run.transcribe(request, cancel: cancel, events: events)
            }
        } onCancel: {
            cancel.set()
        }
    }
}

extension CohereTranscriber {
    struct Run: Sendable {
        let files: CohereFiles
        let detectorURL: URL?
        let runtime: CohereSpeechRuntime
        let profile: CohereFinalProfile
        let rawCache: (any CohereRawCaching)?
        let vadFactory: CohereTranscriber.VADProbabilityFactory
        let languageClassifier: @Sendable () -> CohereLanguage.Classifier?
        let availableMemory: @Sendable () -> Int64?
        let physicalCores: Int
        let preferMetal: Bool
        let nanoTime: @Sendable () -> UInt64

        func transcribe(_ request: TranscriptionRequest, cancel: CancelFlag,
                        events: @Sendable (TranscriptionEvent) -> Void) throws -> TranscriptionResult {
            let (pcm16k, duration) = try readCanonicalPCM16k(url: request.url, cancel: cancel)
            events(.progress(done: 0, total: duration))

            var decoder: (any CohereDecoding)?
            var inferenceNanoseconds: UInt64 = 0
            func decodeMs() -> Int64 { Int64(inferenceNanoseconds / 1_000_000) }

            let decodeSlice: ([Float]) throws -> CohereRecognizedWords = { samples in
                try cancel.check()
                guard CohereMemory.allows(availableBytes: availableMemory(), loaded: decoder != nil) else {
                    throw JobFailure.memory
                }
                if decoder == nil {
                    do {
                        // Contract §3: ALWAYS null language, VERBATIM, word timestamps.
                        let config = CohereConfig(files, physicalCores: physicalCores, language: nil, preferMetal: preferMetal)
                        decoder = try runtime.makeDecoder(config)
                    } catch {
                        throw JobFailure.model
                    }
                }
                let began = nanoTime()
                let recognized = try decoder!.decode(samples, language: nil)
                inferenceNanoseconds += nanoTime() - began
                // Validate timestamps/timings strictly.
                _ = try CohereWords.decodedWords(recognized)
                return recognized
            }

            let makeVAD: () throws -> ([Float]) throws -> Float = {
                guard let detectorURL else {
                    // Fallback when no VAD file is installed on device: mark every frame voiced so the
                    // SpeechGate durationLimit splits long audio deterministically without dropping speech.
                    return { _ in 1.0 }
                }
                return try vadFactory(detectorURL)
            }

            let track = CohereFinalPipeline.TrackInput(
                id: request.url.lastPathComponent,
                speaker: "",
                pcm16k: pcm16k,
                offsetMs: 0,
                audioEndMs: Int64(pcm16k.count) * 1000 / Int64(CohereFinal.rate)
            )
            let output = try CohereFinalPipeline.run(
                tracks: [track],
                profile: profile,
                modelIdentity: CohereTranscriber.modelIdentity,
                makeVAD: makeVAD,
                decode: decodeSlice,
                rawCache: rawCache,
                languageClassifier: languageClassifier,
                checkCancellation: cancel.check,
                onProgress: { doneSamples, totalSamples in
                    guard totalSamples > 0 else { return }
                    let fraction = min(1.0, Double(doneSamples) / Double(totalSamples))
                    events(.progress(done: duration * fraction, total: duration))
                }
            )
            try cancel.check()
            events(.progress(done: duration, total: duration))
            return TranscriptionResult(
                segments: TranscriptSegment.segments(of: output.words),
                segmentation: "cohere-final:\(profile.rawValue);fir97-hpf100-silero6.3-gate",
                inferenceMs: decodeMs(),
                speakers: nil,
                reportedLanguage: output.language,
                recognitionProfile: output.profile.rawValue
            )
        }

        /// Reads canonical 16 kHz mono float32 PCM using `WhistleAudioReader` + `WhistleResampler` (exact GNOME
        /// centred FIR97 for 48 kHz -> 16 kHz, pass-through for 16 kHz).
        private func readCanonicalPCM16k(url: URL, cancel: CancelFlag) throws -> ([Float], TimeInterval) {
            let reader: WhistleAudioReader
            do {
                reader = try WhistleAudioReader(url: url, position: 0, checkCancellation: cancel.check)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as TranscriptionError {
                throw error
            } catch {
                throw TranscriptionError.failed(.open)
            }
            var resampler: WhistleResampler
            do {
                resampler = try WhistleResampler(rate: reader.rate)
            } catch {
                throw TranscriptionError.failed(.audio)
            }
            var pcm: [Float] = []
            let expected = reader.rate == 16_000
                ? reader.inputFrames(through: reader.length)
                : (reader.inputFrames(through: reader.length) + 2) / 3
            pcm.reserveCapacity(max(0, expected))
            while let block = try reader.next() {
                try cancel.check()
                pcm.append(contentsOf: resampler.feed(block, final: false))
            }
            pcm.append(contentsOf: resampler.feed([], final: true))
            let duration = max(reader.duration, Double(pcm.count) / Double(CohereFinal.rate))
            return (pcm, duration)
        }
    }
}
