import AVFoundation
import CassiniCore
import CassiniEngine
import CassiniNotebook

/// Cohere Transcribe 2 Nano Q4_K_M over `transcribe.cpp` 0.6.0 (`CohereSpeechRuntime`): reads 16 kHz mono float32
/// audio, cuts into 28 s windows via `IncrementalTranscript`, and decodes each window through `ParakeetDecode` with
/// Silero VAD v6.3 (`SPEECH` cutting when installed, `QUIET` otherwise), emitting 10 ms word timestamps and
/// punctuation.
///
/// Mirrors `ParakeetTranscriber` for threading (`InferenceThread.speech`), per-session SHA-256 verification
/// (`ModelVerifier`), memory checks (`CohereMemory`), speaker diarization, resume, and cancellation.
public struct CohereTranscriber: Transcribing {
    public struct Models: Sendable {
        public var root: URL
        public var verifier: ModelVerifier

        public init(root: URL, verifier: ModelVerifier = .shared) {
            self.root = root
            self.verifier = verifier
        }

        var speechReady: Bool { ModelCatalog.cohereNano.ready(in: root) }
        var detectorReady: Bool { ModelCatalog.vad.ready(in: root) }
        var detector: URL { URL(fileURLWithPath: ModelCatalog.vad.path(in: root, ModelCatalog.sileroVad.name)) }

        var needsCheck: Bool {
            !verifier.isChecked(ModelCatalog.cohereNano, in: root)
                || (detectorReady && !verifier.isChecked(ModelCatalog.vad, in: root))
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
            guard detectorReady else { return nil }
            do {
                return try verifier.verify(ModelCatalog.vad, in: root, cancelled: cancelled) ? detector : nil
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return nil
            }
        }
    }

    private let models: Models
    private let runtime: CohereSpeechRuntime
    private let availableMemory: @Sendable () -> Int64?
    private let physicalCores: @Sendable () -> Int
    private let thread: InferenceThread
    private let nanoTime: @Sendable () -> UInt64

    public init(models: Models, runtime: CohereSpeechRuntime,
                availableMemory: @escaping @Sendable () -> Int64? = TranscriptionJob.availableMemory,
                physicalCores: @escaping @Sendable () -> Int = { ProcessInfo.processInfo.processorCount },
                nanoTime: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        self.init(models: models, runtime: runtime, availableMemory: availableMemory,
                  physicalCores: physicalCores, thread: .speech, nanoTime: nanoTime)
    }

    init(models: Models, runtime: CohereSpeechRuntime, availableMemory: @escaping @Sendable () -> Int64?,
         physicalCores: @escaping @Sendable () -> Int, thread: InferenceThread,
         nanoTime: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        self.models = models; self.runtime = runtime; self.availableMemory = availableMemory
        self.physicalCores = physicalCores; self.thread = thread; self.nanoTime = nanoTime
    }

    public var recognizer: SpeechRecognizer { .cohereNano }

    public func segmentation() async -> String? {
        DecodeCutting.incrementalProvenance(detectorReady: models.detectorReady)
    }

    public func assetStatus(locale: Locale) async -> ModelPartStatus { models.speechReady ? .ready : .notDownloaded }

    public func speechLanguages() async -> [SpeechLanguage] { [] }

    public func installAssets(locale: Locale, progress: @escaping @Sendable (InstallProgress) -> Void) async throws {}

    public var assetInstallBytes: Int64 { CohereNanoInstall.requiredFreeBytes(root: models.root) }

    public func transcribe(_ request: TranscriptionRequest,
                           events: @escaping @Sendable (TranscriptionEvent) -> Void) async throws -> TranscriptionResult {
        try Task.checkCancellation()
        let files = CohereFiles(root: models.root)
        guard models.speechReady, files.present() else { throw TranscriptionError.failed(.model) }
        let models = models, runtime = runtime, availableMemory = availableMemory
        let cores = physicalCores(), nanoTime = nanoTime
        if models.needsCheck { events(.preparingModel(.checking)) }
        let cancel = CancelFlag()
        return try await withTaskCancellationHandler {
            try await thread.run {
                let detector = try models.checked(cancel: cancel)
                let run = Run(files: files, detector: detector, runtime: runtime,
                              availableMemory: availableMemory, physicalCores: cores, nanoTime: nanoTime)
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
        let detector: URL?
        let runtime: CohereSpeechRuntime
        let availableMemory: @Sendable () -> Int64?
        let physicalCores: Int
        let nanoTime: @Sendable () -> UInt64

        static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(Limits.asrRate), channels: 1,
                                          interleaved: false)!

        func transcribe(_ request: TranscriptionRequest, cancel: CancelFlag,
                        events: @Sendable (TranscriptionEvent) -> Void) throws -> TranscriptionResult {
            let reader: FileReader
            do { reader = try FileReader(url: request.url, from: 0, to: Self.format, downmix: true, checkCancellation: cancel.check) }
            catch is CancellationError { throw CancellationError() } catch {
                throw TranscriptionError.failed(.open)
            }
            let total = reader.duration
            let resume = request.resume
            let speakers = request.speakers
            defer { speakers?.close() }
            if let resume, !resume.recognition.valid { throw TranscriptionError.failed(.checkpointMismatch) }
            events(.progress(done: TimeInterval(resume?.recognition.doneMs ?? 0) / 1000, total: total))

            let speech: (any SpeechDetecting)? = detector.flatMap { try? runtime.makeDetector(SileroConfig(model: $0)) }
            var decoder: CohereWordDecoder?
            var inferenceNanoseconds: UInt64 = 0
            var input: SpeechInput?
            let requestedLang = CohereWords.normalizedLanguage(request.language)

            let recognize = { (audio: PcmAudio, startMs: Int64) throws -> Transcript in
                try cancel.check()
                guard CohereMemory.allows(availableBytes: availableMemory(), loaded: decoder != nil) else {
                    throw JobFailure.memory
                }
                if decoder == nil {
                    do {
                        let config = CohereConfig(files, physicalCores: physicalCores, language: requestedLang)
                        decoder = CohereWordDecoder(try runtime.makeDecoder(config), language: requestedLang,
                                                    cancelled: { cancel.isSet })
                    } catch {
                        throw JobFailure.model
                    }
                }
                let began = nanoTime()
                let start = startMs * Int64(Limits.asrRate) / 1000
                let detectorInput = speech.map { _ in Self.detectorInput(input, from: start, audio) }
                let decoded = try ParakeetDecode.transcribe(audio, decoder: decoder!, detector: speech,
                                                            detectorInput: detectorInput, policy: .wholeSpans,
                                                            cutting: DecodeCutting.cutting(detectorReady: speech != nil))
                inferenceNanoseconds += nanoTime() - began
                input?.discard(before: start + Int64(audio.samples.count - IncrementalTranscript.overlapSamples))
                let words = Transcript(decoded.words.map { Word("", $0.startMs, $0.endMs, $0.text) })
                try cancel.check()
                return try speakers?.window(audio, startMs: startMs, words: words) { try cancel.check() } ?? words
            }
            func decodeMs() -> Int64 { Int64(inferenceNanoseconds / 1_000_000) }

            var transcript: IncrementalTranscript?
            var position: Int64 = 0
            var window: [Float] = []
            if speech != nil { input = SpeechInput(start: resume?.recognition.start ?? 0) }
            if resume == nil { transcript = try IncrementalTranscript(recognize: recognize) }
            var reportedMs = resume?.recognition.doneMs ?? 0
            while let (buffer, _) = reader.nextBuffer() {
                try cancel.check()
                let count = Int(buffer.frameLength)
                let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: count))
                var offset = 0
                if transcript == nil, let resume {
                    let need = Int(min(Int64(count), resume.recognition.position - position))
                    let windowStart = Int(max(0, resume.recognition.start - position))
                    if windowStart < need { window.append(contentsOf: samples[windowStart..<need]) }
                    position += Int64(need)
                    offset = need
                    guard position == resume.recognition.position else { continue }
                    input?.append(window)
                    transcript = try restored(resume, window, recognize)
                }
                guard let transcript, offset < count else { continue }
                let rest = offset == 0 ? samples : Array(samples[offset...])
                input?.append(rest)
                try transcript.accept(rest, count: rest.count)
                position += Int64(rest.count)
                if transcript.doneMs > reportedMs {
                    reportedMs = transcript.doneMs
                    let state = transcript.checkpoint()
                    events(.window(TranscriptWindow(words: state.words, recognition: RecognitionCheckpoint(state),
                                                    inferenceMs: decodeMs(), speakers: speakers?.checkpoint())))
                    events(.progress(done: TimeInterval(reportedMs) / 1000, total: total))
                }
            }
            try cancel.check()
            guard reader.failure == nil, reader.reachedEnd else { throw TranscriptionError.failed(.open) }
            if transcript == nil, let resume {
                guard position == resume.recognition.position else { throw TranscriptionError.failed(.open) }
                input?.append(window)
                transcript = try restored(resume, window, recognize)
            }
            guard let transcript else { throw TranscriptionError.failed(.open) }
            let words = try transcript.finish().words
            events(.progress(done: total, total: total))
            return TranscriptionResult(segments: TranscriptSegment.segments(of: words),
                                       segmentation: DecodeCutting.incrementalProvenance(detectorReady: speech != nil),
                                       inferenceMs: decodeMs(), speakers: speakers?.checkpoint())
        }

        static func detectorInput(_ input: SpeechInput?, from start: Int64, _ audio: PcmAudio) -> [Float] {
            if let held = input?.window(from: start, count: audio.samples.count) { return held }
            var filter = SpeechInputFilter()
            return filter(audio.samples)
        }

        private func restored(_ resume: TranscriptResume, _ window: [Float],
                              _ recognize: @escaping (PcmAudio, Int64) throws -> Transcript) throws -> IncrementalTranscript {
            do {
                return try IncrementalTranscript(restored: resume.recognition.state(window: window, words: resume.words),
                                                 recognize: recognize)
            } catch {
                throw TranscriptionError.failed(.checkpointMismatch)
            }
        }
    }
}
