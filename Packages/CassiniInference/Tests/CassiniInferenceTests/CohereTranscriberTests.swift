import AVFoundation
import Foundation
import Synchronization
import Testing
import CassiniAudio
import CassiniCore
import CassiniEngine
import CassiniEngineTesting
@testable import CassiniInference
import CassiniNotebook
import CassiniWhistle

@Suite struct CohereTranscriberTests {
    private final class FakeCohereDecoder: CohereDecoding, @unchecked Sendable {
        let receivedThreads: Int32
        let receivedLanguage: String?
        let decodeLanguages = Mutex<[String?]>([])
        let calls = Mutex(0)
        private let handler: @Sendable ([Float]) throws -> CohereRecognizedWords

        init(config: CohereConfig, result: CohereRecognizedWords) {
            self.receivedThreads = config.numThreads
            self.receivedLanguage = config.language
            self.handler = { _ in result }
        }

        init(config: CohereConfig, handler: @escaping @Sendable ([Float]) throws -> CohereRecognizedWords) {
            self.receivedThreads = config.numThreads
            self.receivedLanguage = config.language
            self.handler = handler
        }

        func decode(_ samples: [Float], language: String?) throws -> CohereRecognizedWords {
            calls.withLock { $0 += 1 }
            decodeLanguages.withLock { $0.append(language) }
            return try handler(samples)
        }
    }

    private final class FakeDetector: SpeechDetecting, @unchecked Sendable {
        func reset() {}
        func acceptWaveform(_ window: [Float]) {}
        func empty() -> Bool { true }
        func front() -> SpeechFeed.Segment { SpeechFeed.Segment(0, []) }
        func pop() {}
        func flush() {}
    }

    private func writeWav(to url: URL, seconds: Int, amplitude: Float = 0.25) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames = AVAudioFrameCount(seconds * 16_000)
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buf.frameLength = frames
        let ch = buf.floatChannelData![0]
        for i in 0..<Int(frames) { ch[i] = amplitude * sin(2 * Float.pi * 440 * Float(i) / 16_000) }
        try file.write(from: buf)
    }

    private func installFakeCohereModel(in dir: URL, hashMatches: Bool = true) throws -> ModelVerifier {
        let modelDir = ModelCatalog.cohereNano.directory(in: dir)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        let gguf = modelDir.appendingPathComponent(ModelCatalog.cohereNanoModel.name)
        FileManager.default.createFile(atPath: gguf.path, contents: nil)
        let fh = try FileHandle(forWritingTo: gguf)
        try fh.truncate(atOffset: UInt64(ModelCatalog.cohereNanoModel.size))
        try fh.close()
        try Data("notice\n".utf8).write(to: modelDir.appendingPathComponent(ModelDescriptor.noticeFile))

        let hash = hashMatches ? ModelCatalog.cohereNanoModel.sha256 : String(repeating: "0", count: 64)
        let verifier = ModelVerifier { _, _, _ in hash }
        if hashMatches {
            verifier.markVerified(ModelCatalog.cohereNano, in: dir)
        }
        return verifier
    }

    /// Produces a deterministic 16 kHz PCM buffer whose 512-sample frames carry voiced regions at `voicedRanges`.
    private func makeTwoSpanPCM() -> ([Float], @Sendable () -> ([Float]) -> Float) {
        // Total 5.6 seconds (89,600 samples = 175 * 512):
        // Span 1 voiced: frames 2..20 (samples 1024..10240), followed by 20 quiet frames (~640ms silence >= 9600 samples)
        // Span 2 voiced: frames 55..85 (samples 28160..43520), followed by quiet frames to end.
        // Gap between span 1 end and span 2 start is <= 24000 samples (1.5s), and both spans are <= 64000 samples (4s).
        let total = 175 * 512
        var pcm = [Float](repeating: 0, count: total)
        for frame in 2..<20 {
            let start = frame * 512
            for i in 0..<512 { pcm[start + i] = 0.25 }
        }
        for frame in 55..<85 {
            let start = frame * 512
            for i in 0..<512 { pcm[start + i] = 0.50 }
        }
        let makeVAD: @Sendable () -> ([Float]) -> Float = {
            return { frame in
                let peak = frame.reduce(Float(0)) { max($0, abs($1)) }
                return peak > 0.1 ? 0.95 : 0.01
            }
        }
        return (pcm, makeVAD)
    }

    @Test func cohereTranscriberEmitsTenMillisecondWordsCapsThreadsAndForcesNullLanguage() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let verifier = try installFakeCohereModel(in: dir)
        let wav = dir.appendingPathComponent("sample.wav")
        try writeWav(to: wav, seconds: 2, amplitude: 0.25)

        let capturedThreads = Mutex<Int32>(0)
        let capturedConfigLang = Mutex<String?>("sentinel")
        let capturedDecodeLang = Mutex<String?>("sentinel")
        let runtime = CohereSpeechRuntime(
            makeDecoder: { config in
                capturedThreads.withLock { $0 = config.numThreads }
                capturedConfigLang.withLock { $0 = config.language }
                let dec = FakeCohereDecoder(config: config, result: CohereRecognizedWords(
                    text: "Buongiorno a tutti oggi parliamo della nostra prossima riunione.",
                    words: [
                        CohereRawWord(text: "Buongiorno", startMs: 100, endMs: 420),
                        CohereRawWord(text: "a", startMs: 450, endMs: 520),
                        CohereRawWord(text: "tutti", startMs: 550, endMs: 890),
                        CohereRawWord(text: "oggi", startMs: 910, endMs: 1120),
                        CohereRawWord(text: "parliamo", startMs: 1150, endMs: 1490),
                        CohereRawWord(text: "della", startMs: 1510, endMs: 1680),
                        CohereRawWord(text: "nostra", startMs: 1700, endMs: 1900),
                    ]
                ))
                return dec
            },
            makeDetector: { _ in FakeDetector() }
        )

        let transcriber = CohereTranscriber(
            models: .init(root: dir, verifier: verifier),
            runtime: runtime,
            profile: { .vadFinalV1 },
            availableMemory: { 2 << 30 },
            physicalCores: { 8 }
        )
        // Even if caller supplies a language hint ("en-US"), contract §3 forbids passing it to ASR.
        let request = TranscriptionRequest(url: wav, language: "en-US", resume: nil, allowDownload: false, speakers: nil)
        let result = try await transcriber.transcribe(request) { _ in }

        #expect(capturedThreads.withLock { $0 } == 4)
        #expect(capturedConfigLang.withLock { $0 } == nil)
        _ = capturedDecodeLang
        #expect(result.recognitionProfile == CohereFinalProfile.vadFinalV1.rawValue)
        #expect(result.reportedLanguage == "it")

        let words: [TimedWord] = result.segments.flatMap(\.words)
        #expect(words.map(\.text) == ["Buongiorno", "a", "tutti", "oggi", "parliamo", "della", "nostra"])
        #expect(words.map { Int(($0.start * 1000).rounded()) } == [100, 450, 550, 910, 1150, 1510, 1700])
        #expect(words.map { Int(($0.end * 1000).rounded()) } == [420, 520, 890, 1120, 1490, 1680, 1900])
    }

    @Test func cohereTranscriberVerifiesWeightHashNotJustFilename() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-hash-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let verifier = try installFakeCohereModel(in: dir, hashMatches: false)
        let wav = dir.appendingPathComponent("sample.wav")
        try writeWav(to: wav, seconds: 1, amplitude: 0.25)

        let runtime = CohereSpeechRuntime(
            makeDecoder: { config in FakeCohereDecoder(config: config, result: CohereRecognizedWords(text: "", words: [])) },
            makeDetector: { _ in FakeDetector() }
        )
        let transcriber = CohereTranscriber(
            models: .init(root: dir, verifier: verifier),
            runtime: runtime,
            availableMemory: { 2 << 30 },
            physicalCores: { 4 }
        )
        let request = TranscriptionRequest(url: wav, language: "", resume: nil, allowDownload: false, speakers: nil)
        await #expect(throws: TranscriptionError.failed(.modelVerify)) {
            _ = try await transcriber.transcribe(request) { _ in }
        }
    }

    @Test func cohereTranscriberRejectsLowMemory() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-mem-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let verifier = try installFakeCohereModel(in: dir)
        let wav = dir.appendingPathComponent("sample.wav")
        try writeWav(to: wav, seconds: 1, amplitude: 0.25)

        let runtime = CohereSpeechRuntime(
            makeDecoder: { config in FakeCohereDecoder(config: config, result: CohereRecognizedWords(text: "", words: [])) },
            makeDetector: { _ in FakeDetector() }
        )
        let transcriber = CohereTranscriber(
            models: .init(root: dir, verifier: verifier),
            runtime: runtime,
            availableMemory: { 200 << 20 },
            physicalCores: { 4 }
        )
        let request = TranscriptionRequest(url: wav, language: "", resume: nil, allowDownload: false, speakers: nil)
        await #expect(throws: JobFailure.memory) {
            _ = try await transcriber.transcribe(request) { _ in }
        }
    }

    @Test func pipelineSupportsDefaultAndContextProfilesWithAcceptedAndRejectedJoins() throws {
        let (pcm, makeVAD) = makeTwoSpanPCM()
        let track = CohereFinalPipeline.TrackInput(id: "t1", speaker: "source", pcm16k: pcm)

        let decoder: ([Float]) -> CohereRecognizedWords = { slice in
            // Joined slice is longer than either individual span (> 40,000 samples).
            if slice.count > 40_000 {
                return CohereRecognizedWords(
                    text: "Buongiorno a tutti. Oggi parliamo della nostra prossima riunione.",
                    words: [
                        CohereRawWord(text: "Buongiorno", startMs: 100, endMs: 400),
                        CohereRawWord(text: "a", startMs: 420, endMs: 480),
                        CohereRawWord(text: "tutti.", startMs: 500, endMs: 800),
                        CohereRawWord(text: "Oggi", startMs: 1750, endMs: 1950),
                        CohereRawWord(text: "parliamo", startMs: 2000, endMs: 2250),
                        CohereRawWord(text: "della", startMs: 2280, endMs: 2420),
                        CohereRawWord(text: "nostra", startMs: 2450, endMs: 2650),
                    ]
                )
            }
            // Individual spans distinguished by amplitude (0.25 vs 0.50).
            let peak = slice.reduce(Float(0)) { max($0, abs($1)) }
            if peak < 0.35 {
                return CohereRecognizedWords(
                    text: "Buongiorno a tutti.",
                    words: [
                        CohereRawWord(text: "Buongiorno", startMs: 100, endMs: 400),
                        CohereRawWord(text: "a", startMs: 420, endMs: 480),
                        CohereRawWord(text: "tutti.", startMs: 500, endMs: 800),
                    ]
                )
            } else {
                return CohereRecognizedWords(
                    text: "Oggi parliamo della nostra prossima riunione.",
                    words: [
                        CohereRawWord(text: "Oggi", startMs: 100, endMs: 300),
                        CohereRawWord(text: "parliamo", startMs: 320, endMs: 600),
                        CohereRawWord(text: "della", startMs: 620, endMs: 800),
                        CohereRawWord(text: "nostra", startMs: 820, endMs: 1020),
                    ]
                )
            }
        }

        // Default profile: cohere-vad-final-v1 (no join, 2 segments, offline Italian label)
        let defaultOut = try CohereFinalPipeline.run(
            tracks: [track],
            profile: .vadFinalV1,
            modelIdentity: CohereTranscriber.modelIdentity,
            makeVAD: makeVAD,
            decode: decoder
        )
        #expect(defaultOut.profile == .vadFinalV1)
        #expect(defaultOut.emittedSegments.count == 2)
        #expect(defaultOut.emittedSegments.allSatisfy { $0.reason != CohereFinal.joinedReason })
        #expect(defaultOut.language == "it")

        // Context profile: cohere-final-v1 (accepted join -> 1 segment with reason cohereContextV1)
        let contextOut = try CohereFinalPipeline.run(
            tracks: [track],
            profile: .contextFinalV1,
            modelIdentity: CohereTranscriber.modelIdentity,
            makeVAD: makeVAD,
            decode: decoder
        )
        #expect(contextOut.profile == .contextFinalV1)
        #expect(contextOut.emittedSegments.count == 1)
        #expect(contextOut.emittedSegments[0].reason == CohereFinal.joinedReason)
        #expect(contextOut.rejectedJoinCount == 0)
        #expect(contextOut.decoderCalls == 1)
        #expect(contextOut.language == "it")

        // Rejected join: joined candidate puts a word midpoint inside the newly covered gap -> rejected!
        // Replacement must emit ONLY the two original spans; rejected English hallucination must NEVER appear or affect language!
        let rejectingDecoder: ([Float]) -> CohereRecognizedWords = { slice in
            if slice.count > 40_000 {
                // Midpoint ~1350ms falls right inside the silence gap between span 1 end and span 2 start!
                return CohereRecognizedWords(
                    text: "Today we are going to hallucinate inside the silence gap",
                    words: [
                        CohereRawWord(text: "Today", startMs: 1300, endMs: 1400),
                        CohereRawWord(text: "hallucination", startMs: 1400, endMs: 1480),
                    ]
                )
            }
            return decoder(slice)
        }

        let rejectedOut = try CohereFinalPipeline.run(
            tracks: [track],
            profile: .contextFinalV1,
            modelIdentity: CohereTranscriber.modelIdentity,
            makeVAD: makeVAD,
            decode: rejectingDecoder
        )
        #expect(rejectedOut.rejectedJoinCount == 1)
        #expect(rejectedOut.words == defaultOut.words)
        #expect(rejectedOut.language == "it")
        #expect(!rejectedOut.words.contains(where: { $0.text == "Today" || $0.text == "hallucination" }))
    }

    @Test func cacheEquivalenceAcrossEmptyPartialWarmStaleAndSuspendedResume() throws {
        let (pcm, makeVAD) = makeTwoSpanPCM()
        let track = CohereFinalPipeline.TrackInput(id: "t1", speaker: "source", pcm16k: pcm)

        // Force a join rejection so BOTH joined and component span cache paths are exercised!
        let decoder: ([Float]) -> CohereRecognizedWords = { slice in
            if slice.count > 40_000 {
                return CohereRecognizedWords(
                    text: "no no no no no no no no",
                    words: (0..<8).map { i in CohereRawWord(text: "no", startMs: Int64(i * 40), endMs: Int64(i * 40 + 30)) }
                )
            }
            let peak = slice.reduce(Float(0)) { max($0, abs($1)) }
            if peak < 0.35 {
                return CohereRecognizedWords(
                    text: "Buongiorno a tutti.",
                    words: [
                        CohereRawWord(text: "Buongiorno", startMs: 100, endMs: 400),
                        CohereRawWord(text: "a", startMs: 420, endMs: 480),
                        CohereRawWord(text: "tutti.", startMs: 500, endMs: 800),
                    ]
                )
            } else {
                return CohereRecognizedWords(
                    text: "Oggi parliamo della nostra prossima riunione.",
                    words: [
                        CohereRawWord(text: "Oggi", startMs: 100, endMs: 300),
                        CohereRawWord(text: "parliamo", startMs: 320, endMs: 600),
                        CohereRawWord(text: "della", startMs: 620, endMs: 800),
                        CohereRawWord(text: "nostra", startMs: 820, endMs: 1020),
                    ]
                )
            }
        }

        // 1. Cold (authoritative)
        let cold = try CohereFinalPipeline.run(
            tracks: [track],
            profile: .contextFinalV1,
            modelIdentity: CohereTranscriber.modelIdentity,
            makeVAD: makeVAD,
            decode: decoder,
            rawCache: nil
        )
        #expect(cold.rejectedJoinCount == 1)
        #expect(cold.decoderCalls == 3) // 1 rejected join + 2 component spans

        // 2. Empty cache -> warms cache
        let warmCache = CohereRawCache()
        let empty = try CohereFinalPipeline.run(
            tracks: [track],
            profile: .contextFinalV1,
            modelIdentity: CohereTranscriber.modelIdentity,
            makeVAD: makeVAD,
            decode: decoder,
            rawCache: warmCache
        )
        #expect(empty.words == cold.words)
        #expect(empty.language == cold.language)

        // 3. Warm cache (0 decoder calls, 3 cache hits)
        let warm = try CohereFinalPipeline.run(
            tracks: [track],
            profile: .contextFinalV1,
            modelIdentity: CohereTranscriber.modelIdentity,
            makeVAD: makeVAD,
            decode: { _ in Issue.record("Warm cache should not call decoder"); return CohereRecognizedWords(text: "", words: []) },
            rawCache: warmCache
        )
        #expect(warm.decoderCalls == 0)
        #expect(warm.cacheHits == 3)
        #expect(warm.words == cold.words)
        #expect(warm.language == cold.language)

        // 4. Background suspension / partial cache -> resume produces identical final
        let partialCache = CohereRawCache()
        var callCount = 0
        #expect(throws: CancellationError.self) {
            _ = try CohereFinalPipeline.run(
                tracks: [track],
                profile: .contextFinalV1,
                modelIdentity: CohereTranscriber.modelIdentity,
                makeVAD: makeVAD,
                decode: { slice in
                    callCount += 1
                    if callCount == 3 { throw CancellationError() } // suspend after 2nd decode
                    return decoder(slice)
                },
                rawCache: partialCache
            )
        }
        let resumed = try CohereFinalPipeline.run(
            tracks: [track],
            profile: .contextFinalV1,
            modelIdentity: CohereTranscriber.modelIdentity,
            makeVAD: makeVAD,
            decode: decoder,
            rawCache: partialCache
        )
        #expect(resumed.cacheHits == 2)
        #expect(resumed.decoderCalls == 1)
        #expect(resumed.words == cold.words)
        #expect(resumed.language == cold.language)

        // 5. Stale / corrupt cache (wrong model identity & invalid inverted timestamps) -> ignored cleanly, identical final
        let staleCache = CohereRawCache(entries: [
            CohereRawCacheKey(modelIdentity: "stale-model@0000", pcmSha256: String(repeating: "a", count: 64), sampleCount: 100):
                CohereRecognizedWords(text: "stale", words: [CohereRawWord(text: "stale", startMs: 0, endMs: 100)]),
            CohereRawCacheKey(modelIdentity: CohereTranscriber.modelIdentity, pcmSha256: String(repeating: "b", count: 64), sampleCount: 100):
                CohereRecognizedWords(text: "corrupt", words: [CohereRawWord(text: "corrupt", startMs: 500, endMs: 100)]),
        ])
        let fromStale = try CohereFinalPipeline.run(
            tracks: [track],
            profile: .contextFinalV1,
            modelIdentity: CohereTranscriber.modelIdentity,
            makeVAD: makeVAD,
            decode: decoder,
            rawCache: staleCache
        )
        #expect(fromStale.words == cold.words)
        #expect(fromStale.language == cold.language)
    }

    @Test func cohereTranscriberStreamsLongAudioInBoundedSpansAndChecksMemoryUpfront() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-bounded-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let verifier = try installFakeCohereModel(in: dir)
        let wav = dir.appendingPathComponent("long.wav")
        // 35 seconds of audio (> 24s context cap) so streaming must split into bounded spans.
        try writeWav(to: wav, seconds: 35, amplitude: 0.25)

        // 1. Low memory must fail BEFORE any VAD frame or decoder call runs.
        let vadFramesOnLowMem = Mutex(0)
        let lowMemTranscriber = CohereTranscriber(
            models: .init(root: dir, verifier: verifier),
            runtime: CohereSpeechRuntime(
                makeDecoder: { config in FakeCohereDecoder(config: config, result: CohereRecognizedWords(text: "", words: [])) },
                makeDetector: { _ in FakeDetector() }
            ),
            vadFactory: { _ in
                return { _ in
                    vadFramesOnLowMem.withLock { $0 += 1 }
                    return 0.95
                }
            },
            availableMemory: { 200 << 20 },
            physicalCores: { 4 }
        )
        let lowReq = TranscriptionRequest(url: wav, language: "", resume: nil, allowDownload: false, speakers: nil)
        await #expect(throws: JobFailure.memory) {
            _ = try await lowMemTranscriber.transcribe(lowReq) { _ in }
        }
        #expect(vadFramesOnLowMem.withLock { $0 } == 0)

        // 2. Normal memory: every decoded slice must be strictly bounded (<= 24s / 384,000 samples), never the full 35s.
        let maxDecodedSlice = Mutex(0)
        let sliceCount = Mutex(0)
        let runtime = CohereSpeechRuntime(
            makeDecoder: { config in
                FakeCohereDecoder(config: config) { slice in
                    maxDecodedSlice.withLock { $0 = max($0, slice.count) }
                    sliceCount.withLock { $0 += 1 }
                    return CohereRecognizedWords(
                        text: "Buongiorno a tutti oggi parliamo.",
                        words: [
                            CohereRawWord(text: "Buongiorno", startMs: 100, endMs: 400),
                            CohereRawWord(text: "a", startMs: 420, endMs: 500),
                            CohereRawWord(text: "tutti", startMs: 520, endMs: 800),
                            CohereRawWord(text: "oggi", startMs: 820, endMs: 1050),
                            CohereRawWord(text: "parliamo.", startMs: 1080, endMs: 1400),
                        ]
                    )
                }
            },
            makeDetector: { _ in FakeDetector() }
        )
        let transcriber = CohereTranscriber(
            models: .init(root: dir, verifier: verifier),
            runtime: runtime,
            profile: { .contextFinalV1 },
            availableMemory: { 2 << 30 },
            physicalCores: { 4 }
        )
        let result = try await transcriber.transcribe(lowReq) { _ in }
        #expect(sliceCount.withLock { $0 } >= 2)
        #expect(maxDecodedSlice.withLock { $0 } <= CohereFinal.capSamples)
        #expect(result.reportedLanguage == "it")
    }

    @Test func cohereTranscriberPersistsRawCacheAcrossTranscriptionJobPauseResumeAndAdapterRecreation() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-resume-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let modelsDir = dir.appendingPathComponent("models", isDirectory: true)
        let verifier = try installFakeCohereModel(in: modelsDir)

        // Create a real NoteStore with a 35s audio note so SpeechGate splits into >= 2 spans.
        let notesRoot = dir.appendingPathComponent("notes", isDirectory: true)
        let store = try NoteStore(root: notesRoot)
        let note = Note(title: "Cohere Resume", audioFilename: "audio.wav")
        try await store.create(note)
        let audioURL = store.audioURL(for: note)
        try writeWav(to: audioURL, seconds: 35, amplitude: 0.25)

        let totalDecoderCalls = Mutex(0)
        let stopSignal = StopSignal()

        func makeTranscriber(pauseAfterFirstDecode: Bool) -> CohereTranscriber {
            let runtime = CohereSpeechRuntime(
                makeDecoder: { config in
                    FakeCohereDecoder(config: config) { _ in
                        if pauseAfterFirstDecode && totalDecoderCalls.withLock({ $0 }) == 1 {
                            throw CancellationError()
                        }
                        let count = totalDecoderCalls.withLock { $0 += 1; return $0 }
                        if pauseAfterFirstDecode && count == 1 {
                            stopSignal.stop(.pause(.user))
                        }
                        return CohereRecognizedWords(
                            text: "Buongiorno a tutti oggi parliamo.",
                            words: [
                                CohereRawWord(text: "Buongiorno", startMs: 100, endMs: 400),
                                CohereRawWord(text: "a", startMs: 420, endMs: 500),
                                CohereRawWord(text: "tutti", startMs: 520, endMs: 800),
                                CohereRawWord(text: "oggi", startMs: 820, endMs: 1050),
                                CohereRawWord(text: "parliamo.", startMs: 1080, endMs: 1400),
                            ]
                        )
                    }
                },
                makeDetector: { _ in FakeDetector() }
            )
            // Uses default shipping CohereDiskRawCache inside the note's work/ directory.
            return CohereTranscriber(
                models: .init(root: modelsDir, verifier: verifier),
                runtime: runtime,
                profile: { .vadFinalV1 },
                availableMemory: { 2 << 30 },
                physicalCores: { 4 }
            )
        }

        struct SimpleHost: TranscriptionJobHost {
            func jobSettings() async -> JobSettings {
                JobSettings(allowSpeechDownload: false, identifySpeakers: false, allowSpeakerDownload: false)
            }
            func applySpeakers(_ analysis: SpeakerAnalysis, to noteID: UUID, generation: Int) async throws {}
        }
        struct NoSpeakers: SpeakerAnalyzing {
            var modelInstallBytes: Int64 { 0 }
            func modelStatus() async -> ModelPartStatus { .notDownloaded }
            func refreshModelStatus() async -> ModelPartStatus { .notDownloaded }
            func installModels(progress: @escaping @Sendable (InstallProgress) -> Void) async throws {}
            func analyze(url: URL, words: [Word], allowDownload: Bool,
                         progress: @escaping @Sendable (SpeakerAnalysisEvent) -> Void) async throws -> SpeakerAnalysis {
                SpeakerAnalysis(turns: [], prints: [], streaming: false)
            }
        }

        let checkpoints = CheckpointFiles(notes: store)
        let provenance = ProvenanceFiles(notes: store)
        let clock = FakeClock(now: Date(timeIntervalSince1970: 1_700_000_000))
        let jobRecord = Job(noteID: note.id, seq: 1, kind: .transcribe, enqueuedAt: clock.now,
                            recognizer: SpeechRecognizer.cohereNano.rawValue)

        // Run 1: pauses right after decoding span 1 (raw cache persisted to work/cohere-raw-cache.json).
        let job1 = TranscriptionJob(
            notes: store,
            transcriber: makeTranscriber(pauseAfterFirstDecode: true),
            analyzer: NoSpeakers(),
            checkpoints: checkpoints,
            provenance: provenance,
            host: SimpleHost(),
            clock: clock
        )
        let outcome1 = await job1.run(jobRecord, stop: stopSignal) { _ in }
        #expect(outcome1 == .paused(.user))
        #expect(totalDecoderCalls.withLock { $0 } == 1)
        let cacheFile = audioURL.deletingLastPathComponent()
            .appendingPathComponent("work", isDirectory: true)
            .appendingPathComponent("cohere-raw-cache.jsonl")
        #expect(FileManager.default.fileExists(atPath: cacheFile.path))

        // Run 2: brand-new CohereTranscriber & TranscriptionJob (simulating app restart / adapter recreation).
        let job2 = TranscriptionJob(
            notes: store,
            transcriber: makeTranscriber(pauseAfterFirstDecode: false),
            analyzer: NoSpeakers(),
            checkpoints: checkpoints,
            provenance: provenance,
            host: SimpleHost(),
            clock: clock
        )
        let outcome2 = await job2.run(jobRecord, stop: StopSignal()) { _ in }
        #expect(outcome2 == .done)
        // Span 1 was reused from disk raw cache; only the remaining span(s) decoded on Run 2.
        #expect(totalDecoderCalls.withLock { $0 } == 3) // 35s / 15s durationLimit = 3 spans total, 0 re-decodes!

        let saved = try #require(await store.note(note.id))
        #expect(saved.language == "it")
        #expect(saved.recordingDetails?.writingDown?.recognitionProfile == CohereFinalProfile.vadFinalV1.rawValue)
        // work/ directory (including cohere-raw-cache.json) is cleaned up on job completion.
        #expect(!FileManager.default.fileExists(atPath: cacheFile.path))
    }
}
