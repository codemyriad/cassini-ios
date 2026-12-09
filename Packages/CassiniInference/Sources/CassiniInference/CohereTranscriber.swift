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
        public var pcmCount: Int
        public var readSlice: @Sendable (Range<Int>) throws -> [Float]
        /// Optional pre-scanned `WhistleSpeechGate` spans produced while streaming PCM to disk in bounded blocks.
        public var precomputedSpans: [CohereFinal.Span]?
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
            self.pcmCount = pcm16k.count
            self.readSlice = { range in Array(pcm16k[range]) }
            self.precomputedSpans = nil
            self.offsetMs = offsetMs
            self.metadata = metadata
            self.sessionPresence = sessionPresence
            self.audioEndMs = audioEndMs
        }

        public init(id: String = "track",
                    speaker: String = "",
                    pcmCount: Int,
                    readSlice: @escaping @Sendable (Range<Int>) throws -> [Float],
                    precomputedSpans: [CohereFinal.Span]? = nil,
                    offsetMs: Double = 0,
                    metadata: CohereFinal.TrackMetadata = .init(),
                    sessionPresence: [Range<Int64>]? = nil,
                    audioEndMs: Int64? = nil) {
            self.id = id
            self.speaker = speaker
            self.pcmCount = pcmCount
            self.readSlice = readSlice
            self.precomputedSpans = precomputedSpans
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
            if let precomputed = track.precomputedSpans {
                spans = precomputed
            } else if track.pcmCount == 0 {
                spans = []
            } else {
                let probability = try makeVAD()
                var gate = WhistleSpeechGate()
                var rawSegments: [WhistleSegment] = []
                let blockSize = CohereFinal.rate // 1 second bounded block
                var cursor = 0
                while cursor < track.pcmCount {
                    try checkCancellation()
                    let end = min(track.pcmCount, cursor + blockSize)
                    let block = try track.readSlice(cursor..<end)
                    rawSegments.append(contentsOf: try gate.feed(block, probability: probability))
                    cursor = end
                }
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
            let lower = max(0, min(span.startSample, track.pcmCount))
            let upper = max(lower, min(span.endSample, track.pcmCount))
            guard upper > lower else { return [] }
            let pcm = try track.readSlice(lower..<upper)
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

        // Step 5: Canonical session-time/track order and offline final-text language label.
        // D47 quote normalization runs in the shared write/attribution path after speaker attribution and merges.
        let ordered = CohereFinal.canonicalOrder(allEmitted)
        let language = evidence.finish()

        return Output(
            words: ordered,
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
/// streams canonical 16 kHz mono float32 PCM (`WhistleAudioReader` + `WhistleResampler`) in bounded 1-second blocks
/// through `WhistleSpeechGate` into a temporary PCM spool file, decodes each planned span once with null language /
/// `VERBATIM` / word timestamps while persisting validated raw span results into the note's `work/` cache for
/// pause/resume survival, and labels emitted text offline with hash-pinned `lid.176.ftz`.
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
    public typealias RawCacheFactory = @Sendable (URL) -> any CohereRawCaching

    /// Default pinned Silero VAD v6.3 factory (`WhistleVAD`, verifies SHA-256 `f6f4407b...` + 100 Hz HPF).
    public static let defaultVADFactory: VADProbabilityFactory = { modelURL in
        let detector = try WhistleVAD(model: modelURL)
        return { frame in try detector.probability(frame) }
    }

    /// Default persistent raw cache inside the note's `work/` directory (cleaned up automatically when
    /// `TranscriptionJob` finishes or discards `work/`).
    public static func defaultRawCache(forAudioURL audioURL: URL) -> any CohereRawCaching {
        let workDir = audioURL.deletingLastPathComponent().appendingPathComponent("work", isDirectory: true)
        return CohereDiskRawCache(fileURL: workDir.appendingPathComponent("cohere-raw-cache.jsonl"))
    }

    /// Model + runtime identity pinned by weight SHA-256 (never just display name) for raw cache keys.
    public static var modelIdentity: String {
        "\(ModelCatalog.cohereNanoProvenanceModel);transcribe.cpp@fcdf11ce"
    }

    private let models: Models
    private let runtime: CohereSpeechRuntime
    private let profile: @Sendable () -> CohereFinalProfile
    private let rawCacheFactory: RawCacheFactory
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
                rawCacheFactory: RawCacheFactory? = nil,
                vadFactory: @escaping VADProbabilityFactory = CohereTranscriber.defaultVADFactory,
                languageClassifier: @escaping @Sendable () -> CohereLanguage.Classifier? = CohereLanguage.defaultClassifier,
                availableMemory: @escaping @Sendable () -> Int64? = TranscriptionJob.availableMemory,
                physicalCores: @escaping @Sendable () -> Int = { ProcessInfo.processInfo.processorCount },
                preferMetal: Bool = true,
                nanoTime: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        let resolvedFactory: RawCacheFactory
        if let rawCache {
            resolvedFactory = { _ in rawCache }
        } else if let rawCacheFactory {
            resolvedFactory = rawCacheFactory
        } else {
            resolvedFactory = CohereTranscriber.defaultRawCache(forAudioURL:)
        }
        self.init(models: models, runtime: runtime, profile: profile, rawCacheFactory: resolvedFactory,
                  vadFactory: vadFactory, languageClassifier: languageClassifier,
                  availableMemory: availableMemory, physicalCores: physicalCores, preferMetal: preferMetal,
                  thread: .speech, nanoTime: nanoTime)
    }

    init(models: Models,
         runtime: CohereSpeechRuntime,
         profile: @escaping @Sendable () -> CohereFinalProfile = { .default },
         rawCacheFactory: @escaping RawCacheFactory = CohereTranscriber.defaultRawCache(forAudioURL:),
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
        self.rawCacheFactory = rawCacheFactory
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
        let rawCache = rawCacheFactory(request.url)
        let vadFactory = vadFactory, languageClassifier = languageClassifier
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
        let rawCache: any CohereRawCaching
        let vadFactory: CohereTranscriber.VADProbabilityFactory
        let languageClassifier: @Sendable () -> CohereLanguage.Classifier?
        let availableMemory: @Sendable () -> Int64?
        let physicalCores: Int
        let preferMetal: Bool
        let nanoTime: @Sendable () -> UInt64

        func transcribe(_ request: TranscriptionRequest, cancel: CancelFlag,
                        events: @Sendable (TranscriptionEvent) -> Void) throws -> TranscriptionResult {
            try cancel.check()
            // Enforce memory headroom before reading/spooling audio so low-memory devices fail cleanly.
            guard CohereMemory.allows(availableBytes: availableMemory(), loaded: false) else {
                throw JobFailure.memory
            }

            let makeVAD: () throws -> ([Float]) throws -> Float = {
                guard let detectorURL else {
                    // Fallback when no VAD file is installed on device: mark every frame voiced so the
                    // SpeechGate durationLimit splits long audio deterministically without dropping speech.
                    return { _ in 1.0 }
                }
                return try vadFactory(detectorURL)
            }

            let spoolURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("cohere-pcm-\(UUID().uuidString).f32")
            defer { try? FileManager.default.removeItem(at: spoolURL) }

            let (totalSamples, duration, spans) = try streamSpoolAndScan(
                audioURL: request.url,
                spoolURL: spoolURL,
                makeVAD: makeVAD,
                cancel: cancel
            )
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

            let reader = try SpoolPCMReader(url: spoolURL, totalSamples: totalSamples)
            let track = CohereFinalPipeline.TrackInput(
                id: request.url.lastPathComponent,
                speaker: "",
                pcmCount: totalSamples,
                readSlice: { range in try reader.read(range) },
                precomputedSpans: spans,
                offsetMs: 0,
                audioEndMs: Int64(totalSamples) * 1000 / Int64(CohereFinal.rate)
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

        /// Streams canonical 16 kHz mono float32 PCM in 1-second blocks through `WhistleAudioReader` +
        /// `WhistleResampler` (exact GNOME centred FIR97) into `spoolURL` while feeding `WhistleSpeechGate`
        /// block-by-block. Peak RAM is O(1) regardless of recording length.
        private func streamSpoolAndScan(
            audioURL: URL,
            spoolURL: URL,
            makeVAD: () throws -> ([Float]) throws -> Float,
            cancel: CancelFlag
        ) throws -> (totalSamples: Int, duration: TimeInterval, spans: [CohereFinal.Span]) {
            let reader: WhistleAudioReader
            do {
                reader = try WhistleAudioReader(url: audioURL, position: 0, checkCancellation: cancel.check)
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

            FileManager.default.createFile(atPath: spoolURL.path, contents: nil)
            let handle = try FileHandle(forWritingTo: spoolURL)
            defer { try? handle.close() }

            let probability = try makeVAD()
            var gate = WhistleSpeechGate()
            var rawSegments: [WhistleSegment] = []
            var totalSamples = 0

            func processBlock(_ block: [Float]) throws {
                guard !block.isEmpty else { return }
                let bytes = block.withUnsafeBytes { Data($0) }
                try handle.write(contentsOf: bytes)
                totalSamples += block.count
                rawSegments.append(contentsOf: try gate.feed(block, probability: probability))
            }

            while let block = try reader.next() {
                try cancel.check()
                guard CohereMemory.allows(availableBytes: availableMemory(), loaded: false) else {
                    throw JobFailure.memory
                }
                let resampled = resampler.feed(block, final: false)
                try processBlock(resampled)
            }
            try cancel.check()
            let tail = resampler.feed([], final: true)
            try processBlock(tail)
            rawSegments.append(contentsOf: gate.flush())

            let spans = rawSegments.map {
                CohereFinal.Span(startSample: $0.startSample, endSample: $0.endSample, reason: $0.reason)
            }
            let duration = max(reader.duration, Double(totalSamples) / Double(CohereFinal.rate))
            return (totalSamples, duration, spans)
        }
    }

    /// Bounded random-access reader over the temporary canonical 16 kHz float32 PCM spool file.
    private final class SpoolPCMReader: @unchecked Sendable {
        private let handle: FileHandle
        private let totalSamples: Int

        init(url: URL, totalSamples: Int) throws {
            self.handle = try FileHandle(forReadingFrom: url)
            self.totalSamples = totalSamples
        }

        func read(_ range: Range<Int>) throws -> [Float] {
            let lower = max(0, min(range.lowerBound, totalSamples))
            let upper = max(lower, min(range.upperBound, totalSamples))
            let count = upper - lower
            guard count > 0 else { return [] }
            try handle.seek(toOffset: UInt64(lower) * UInt64(MemoryLayout<Float>.stride))
            let byteCount = count * MemoryLayout<Float>.stride
            guard let data = try handle.read(upToCount: byteCount), data.count == byteCount else {
                throw TranscriptionError.failed(.open)
            }
            var out = [Float](repeating: 0, count: count)
            _ = out.withUnsafeMutableBytes { data.copyBytes(to: $0) }
            return out
        }

        deinit {
            try? handle.close()
        }
    }
}
