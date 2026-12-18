import ZirmetoCore
import ZirmetoEngine
import ZirmetoEngineTesting
import ZirmetoNotebook
import ZirmetoWhistle
import Foundation
import Synchronization
import Testing
@testable import ZirmetoInference

/// Deterministic, event-gated tests (D88: zero fixed sleeps) for `D-1370` & `D-1367`:
/// - Opportunistic live CAM++ speaker name promotion during Parakeet recording (>= 4 s clean clips, >= 200 MiB headroom,
///   thermal < .serious, not Low Power Mode).
/// - Canonical shedding ladder: CAM++ shed first -> Sortformer shed second -> live ASR shed third -> capture untouched.
/// - 3.25 GiB RAM floor (Whistle-only) & backgrounded capture explicitly skip live diarization & live CAM++.
/// - Fast Stop-time finalization parity & deterministic batch fallback when live Sortformer was shed.
@Suite(.serialized) struct LiveSpeakerStreamingTests {
    // MARK: - Helpers

    private static func make48kPCM16LE(seconds: Int) -> Data {
        let rate = 48_000
        let totalFrames = seconds * rate
        var data = Data(capacity: totalFrames * 2)
        for sec in 0..<seconds {
            let amp = 0.35
            for f in 0..<rate {
                let sampleDouble: Double
                if f >= rate / 4 && f < rate * 3 / 4 {
                    let phase = 2.0 * Double.pi * Double(600 + (sec % 2) * 300) * Double(f) / Double(rate)
                    sampleDouble = sin(phase) * amp
                } else {
                    sampleDouble = 0
                }
                var i16 = Int16(max(-32768, min(32767, Int((sampleDouble * 32768.0).rounded())))).littleEndian
                withUnsafeBytes(of: &i16) { data.append(contentsOf: $0) }
            }
        }
        return data
    }

    private static func writeCAF(to url: URL, sampleRate: Double = 48_000, pcm: Data, finalized: Bool) throws {
        var out = Data()
        out.append(contentsOf: "caff".utf8)
        out.append(contentsOf: [0, 1, 0, 0])
        out.append(contentsOf: "desc".utf8)
        appendBE(&out, Int64(32))
        appendBE(&out, sampleRate.bitPattern)
        out.append(contentsOf: "lpcm".utf8)
        appendBE(&out, UInt32(2))
        appendBE(&out, UInt32(2))
        appendBE(&out, UInt32(1))
        appendBE(&out, UInt32(1))
        appendBE(&out, UInt32(16))
        out.append(contentsOf: "data".utf8)
        appendBE(&out, finalized ? Int64(pcm.count + 4) : Int64(-1))
        appendBE(&out, UInt32(0))
        out.append(pcm)
        try out.write(to: url)
    }

    private static func appendBE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func installSparseModel(_ model: ModelDescriptor, in root: URL) throws {
        let dir = model.directory(in: root)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for artifact in model.artifacts {
            let url = dir.appendingPathComponent(artifact.name)
            FileManager.default.createFile(atPath: url.path, contents: nil)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(artifact.size))
            try handle.close()
        }
        try Data("notices".utf8).write(to: dir.appendingPathComponent(ModelDescriptor.noticeFile))
    }

    private static func unitVector(axis: Int, dim: Int = VoiceprintModel.dimension) -> [Float] {
        var v = [Float](repeating: 0, count: dim)
        v[axis] = 1
        return v
    }

    private static func makeSavedVoice(name: String, axis: Int) -> SavedVoice {
        let vec = unitVector(axis: axis)
        let print = SpeakerPrint(speakerID: "seed_1", model: VoiceprintModel.sha256, vector: vec, speechSeconds: 12)
        let sample = VoiceSample(noteID: UUID(), print: print)
        return SavedVoice(id: UUID(), name: name, samples: [sample])
    }

    private final class StubSpeechDetector: SpeechDetecting, @unchecked Sendable {
        func reset() {}
        func acceptWaveform(_ window: [Float]) {}
        func empty() -> Bool { true }
        func front() -> SpeechFeed.Segment { .init(0, []) }
        func pop() {}
        func flush() {}
    }

    private final class TwoSpeakerDecoder: SpeechDecoding {
        func decode(_ samples: [Float]) throws -> RecognizedTokens {
            // Emit words spanning speaker 0 ([1s..12s]) and speaker 1 ([15s..17.5s]).
            var tokens: [String] = []
            var timestamps: [Float] = []
            var durations: [Float] = []
            for sec in 1...11 {
                tokens.append("▁alpha\(sec)")
                timestamps.append(Float(sec))
                durations.append(0.8)
            }
            for sec in 15...17 {
                tokens.append("▁beta\(sec)")
                timestamps.append(Float(sec))
                durations.append(0.6)
            }
            return RecognizedTokens(
                text: tokens.map { $0.replacingOccurrences(of: "▁", with: " ") }.joined().trimmingCharacters(in: .whitespaces),
                tokens: tokens,
                timestamps: timestamps,
                durations: durations
            )
        }
    }

    private final class TwoSpeakerDiarizer: StreamingDiarizer, @unchecked Sendable {
        var turns: [DiarizerTurn] = []
        var elapsedMs: Int64 = 0
        var state: DiarizerState { DiarizerState(cache: [0.25], elapsedMs: elapsedMs, turns: turns) }

        init(restored: DiarizerState?) {
            if let restored {
                turns = restored.turns
                elapsedMs = restored.elapsedMs
            }
        }

        func process(_ audio: PcmAudio, startMs: Int64) throws -> [DiarizerTurn] {
            // Speaker 0 gets 10 s of clean speech (>= 4 s threshold); speaker 1 gets 2.5 s (< 4 s threshold).
            let t0 = DiarizerTurn(startMs + 500, startMs + 12_000, 0)
            let t1 = DiarizerTurn(startMs + 14_800, startMs + 17_300, 1)
            let windowTurns = [t0, t1]
            turns.append(contentsOf: windowTurns)
            elapsedMs += 15
            return windowTurns
        }
    }

    private final class RecordingSpeakerEngines: SpeakerEngines, @unchecked Sendable {
        let diarizerOpens = Mutex(0)
        let printCalls = Mutex(0)
        let onAfterDiarize: (@Sendable () -> Void)?
        let vectorBySlot: @Sendable (String) -> [Float]

        init(
            onAfterDiarize: (@Sendable () -> Void)? = nil,
            vectorBySlot: @escaping @Sendable (String) -> [Float] = { id in
                id.hasSuffix("1") ? LiveSpeakerStreamingTests.unitVector(axis: 0)
                    : LiveSpeakerStreamingTests.unitVector(axis: 1)
            }
        ) {
            self.onAfterDiarize = onAfterDiarize
            self.vectorBySlot = vectorBySlot
        }

        func openDiarizer(restored: DiarizerState?) throws -> any StreamingDiarizer {
            diarizerOpens.withLock { $0 += 1 }
            let inner = TwoSpeakerDiarizer(restored: restored)
            return HookedDiarizer(inner: inner, onAfterProcess: onAfterDiarize)
        }

        func prints(_ audio: any PcmSource, windows: [String: [PrintWindow]],
                    active: () throws -> Void) throws -> [String: Voiceprint] {
            try active()
            printCalls.withLock { $0 += 1 }
            var out: [String: Voiceprint] = [:]
            for (id, wins) in windows {
                try active()
                let totalSamples = wins.reduce(0) { $0 + $1.endSample - $1.startSample }
                let seconds = Double(totalSamples) / Double(audio.sampleRate)
                out[id] = Voiceprint(vector: vectorBySlot(id), seconds: seconds)
            }
            return out
        }

        func run<Value: Sendable>(_ work: @Sendable () throws -> Value) async throws -> Value {
            try work()
        }
    }

    private final class HookedDiarizer: StreamingDiarizer, @unchecked Sendable {
        private let inner: TwoSpeakerDiarizer
        private let onAfterProcess: (@Sendable () -> Void)?
        var turns: [DiarizerTurn] { inner.turns }
        var elapsedMs: Int64 { inner.elapsedMs }
        var state: DiarizerState { inner.state }

        init(inner: TwoSpeakerDiarizer, onAfterProcess: (@Sendable () -> Void)?) {
            self.inner = inner
            self.onAfterProcess = onAfterProcess
        }

        func process(_ audio: PcmAudio, startMs: Int64) throws -> [DiarizerTurn] {
            let result = try inner.process(audio, startMs: startMs)
            onAfterProcess?()
            return result
        }
    }

    private final class StubAnalyzer: SpeakerAnalyzing, @unchecked Sendable {
        let engines: RecordingSpeakerEngines
        let wholeFileCalls = Mutex(0)
        let prefix: String
        var modelInstallBytes: Int64 { 0 }

        init(engines: RecordingSpeakerEngines, prefix: String = "batch_") {
            self.engines = engines
            self.prefix = prefix
        }

        func modelStatus() async -> ModelPartStatus { .ready }
        func refreshModelStatus() async -> ModelPartStatus { .ready }
        func printsReady() async -> Bool { true }
        func installModels(progress: @escaping @Sendable (InstallProgress) -> Void) async throws {}
        func streamingEngines() async -> (any SpeakerEngines)? { engines }
        func analyze(url: URL, words: [Word], allowDownload: Bool,
                     progress: @escaping @Sendable (SpeakerAnalysisEvent) -> Void) async throws -> SpeakerAnalysis {
            wholeFileCalls.withLock { $0 += 1 }
            let turns = [
                SpeakerTurn(speakerID: "\(prefix)1", start: 0.5, end: 12.0),
                SpeakerTurn(speakerID: "\(prefix)2", start: 14.8, end: 17.3)
            ]
            let prints = [
                SpeakerPrint(speakerID: "\(prefix)1", model: VoiceprintModel.sha256,
                             vector: LiveSpeakerStreamingTests.unitVector(axis: 0), speechSeconds: 10.0)
            ]
            return SpeakerAnalysis(turns: turns, prints: prints, elapsedMs: 20, streaming: false, printsReady: true)
        }
    }

    private final class StubJobHost: TranscriptionJobHost, @unchecked Sendable {
        let savedVoices: [SavedVoice]
        let notes: NoteStore
        let autoName: Bool
        let appliedAnalysis = Mutex<SpeakerAnalysis?>(nil)

        init(notes: NoteStore, savedVoices: [SavedVoice], autoName: Bool) {
            self.notes = notes
            self.savedVoices = savedVoices
            self.autoName = autoName
        }

        func jobSettings() async -> JobSettings {
            JobSettings(allowSpeechDownload: true, identifySpeakers: true, allowSpeakerDownload: true,
                        voicesGeneration: 0, automaticallyNameVoices: autoName)
        }

        func liveVoices(generation: Int) async -> @Sendable () -> [SavedVoice] {
            let voices = savedVoices
            return { voices }
        }

        func applySpeakers(_ analysis: SpeakerAnalysis, to noteID: UUID, generation: Int) async throws {
            appliedAnalysis.withLock { $0 = analysis }
            let savedVoices = self.savedVoices
            let autoName = self.autoName
            _ = try await notes.update(noteID) { note in
                if let attributed = analysis.transcript {
                    note.transcript = attributed
                }
                let matches = VoiceMatcher.match(prints: analysis.prints, voices: savedVoices)
                let names = Dictionary(savedVoices.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
                let speakerIDs = Array(Set(analysis.turns.map(\.speakerID))).sorted()
                note.speakers = speakerIDs.enumerated().map { idx, id in
                    if let m = matches[id], m.automatic && autoName, let voiceName = names[m.voiceID] {
                        return NoteSpeaker(id: id, name: voiceName, match: .auto(voice: m.voiceID, score: m.score),
                                           colourIndex: idx, provenance: .recognised)
                    }
                    return NoteSpeaker(id: id, name: DefaultLabels.placeholder(idx + 1), colourIndex: idx, provenance: .unnamed)
                }
            }
        }
    }

    // MARK: - 1. Opportunistic Live CAM++ Name Promotion (>= 4 s clips + >= 200 MiB headroom)

    @Test func opportunisticLiveCAMPPPromotesEnrolledSpeakerNameDuringParakeetRecording() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let modelsRoot = dir.appendingPathComponent("models", isDirectory: true)
        try Self.installSparseModel(ModelCatalog.parakeet, in: modelsRoot)
        let verifier = ModelVerifier()
        verifier.markVerified(ModelCatalog.parakeet, in: modelsRoot)
        let parakeetModels = ParakeetTranscriber.Models(root: modelsRoot, verifier: verifier)

        let store = try NoteStore(root: dir.appendingPathComponent("notes", isDirectory: true))
        let checkpoints = CheckpointFiles(notes: store)
        let drafts = DraftNamesStore(notes: store)
        let note = Note(title: "LiveCAMPP", audioFilename: "capture.caf")
        try await store.save(note)
        let cafURL = store.audioURL(for: note)
        try Self.writeCAF(to: cafURL, pcm: Self.make48kPCM16LE(seconds: 35), finalized: false)

        let alex = Self.makeSavedVoice(name: "Alex", axis: 0)
        let engines = RecordingSpeakerEngines()
        let runtime = SpeechRuntime(makeDecoder: { _ in TwoSpeakerDecoder() }, makeDetector: { _ in StubSpeechDetector() })
        let liveWords = Mutex<[DraftWord]>([])

        let pre = CAFPrefixPrecomputer(
            checkpoints: checkpoints,
            budget: NativeBudget(),
            mode: { .transcribeWhileRecording },
            engine: {
                .parakeet(.init(
                    models: parakeetModels,
                    runtime: runtime,
                    speakerEngines: { engines },
                    identifySpeakers: { true },
                    printsReady: { true },
                    drafts: drafts,
                    liveVoices: { [alex] },
                    automaticallyNameVoices: { true }
                ))
            },
            pressure: PrecomputePressure(
                isAppActive: { true },
                thermalState: { .nominal },
                availableMemory: { 2 << 30 },
                isLowPowerModeEnabled: { false },
                physicalMemory: { 6 << 30 }
            ),
            safetyMarginFrames: 4_800,
            onLiveWords: { _, words, _ in liveWords.withLock { $0 = words } }
        )

        await pre.runOnce(noteID: note.id, captureURL: cafURL)

        let emitted = liveWords.withLock { $0 }
        #expect(!emitted.isEmpty)
        let speakers = Array(Set(emitted.map(\.speaker))).sorted()
        #expect(speakers.count == 2, "Expected two distinct speakers from streaming Sortformer")
        #expect(engines.diarizerOpens.withLock { $0 } == 1)
        #expect(engines.printCalls.withLock { $0 } == 1, "Expected opportunistic CAM++ live print round")

        let currentNames = drafts.current(note.id)
        let spk1 = try #require(speakers.first(where: { $0.hasSuffix("1") }))
        let spk2 = try #require(speakers.first(where: { $0.hasSuffix("2") }))
        #expect(currentNames.automatic[spk1] == "Alex", "Speaker with >= 4 s clean clips should be auto-named live")
        #expect(currentNames.automatic[spk2] == nil, "Speaker with < 4 s clips must remain provisional")

        // Verify RecordingLiveTranscript renders Alex (non-stone, auto) + Speaker 2 (stone).
        let board = await MainActor.run { RecordingLiveTranscript(drafts: drafts) }
        await MainActor.run {
            board.begin(noteID: note.id)
            board.update(noteID: note.id, words: emitted)
            board.update(noteID: note.id, names: currentNames)
        }
        await board.settle()
        let turns = await MainActor.run { board.transcript.turns }
        #expect(turns.count == 2)
        #expect(turns[0].name == .named("Alex"))
        #expect(turns[0].tint != .stone)
        #expect(turns[0].auto)
        #expect(turns[1].name == .placeholder(2, label: "Speaker 2"))
        #expect(turns[1].tint == .stone)
        #expect(!turns[1].auto)
    }

    // MARK: - 2. Shedding Ladder: CAM++ Shed First Under < 200 MiB Headroom / Thermal / LPM

    @Test func sheddingLadderDropsCAMPPFirstWhileKeepingProvisionalSpeakers() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let modelsRoot = dir.appendingPathComponent("models", isDirectory: true)
        try Self.installSparseModel(ModelCatalog.parakeet, in: modelsRoot)
        let verifier = ModelVerifier()
        verifier.markVerified(ModelCatalog.parakeet, in: modelsRoot)
        let parakeetModels = ParakeetTranscriber.Models(root: modelsRoot, verifier: verifier)

        let store = try NoteStore(root: dir.appendingPathComponent("notes", isDirectory: true))
        let checkpoints = CheckpointFiles(notes: store)
        let drafts = DraftNamesStore(notes: store)
        let note = Note(title: "ShedCAMPP", audioFilename: "capture.caf")
        try await store.save(note)
        let cafURL = store.audioURL(for: note)
        try Self.writeCAF(to: cafURL, pcm: Self.make48kPCM16LE(seconds: 35), finalized: false)

        // Memory starts ample (2 GiB) for Parakeet + Sortformer, then drops to 150 MiB (< 200 MiB) right after Sortformer.
        let availMem = Mutex<Int64>(2 << 30)
        let engines = RecordingSpeakerEngines(onAfterDiarize: {
            availMem.withLock { $0 = 150 << 20 }
        })
        let alex = Self.makeSavedVoice(name: "Alex", axis: 0)
        let runtime = SpeechRuntime(makeDecoder: { _ in TwoSpeakerDecoder() }, makeDetector: { _ in StubSpeechDetector() })
        let liveWords = Mutex<[DraftWord]>([])

        let pre = CAFPrefixPrecomputer(
            checkpoints: checkpoints,
            budget: NativeBudget(),
            mode: { .transcribeWhileRecording },
            engine: {
                .parakeet(.init(
                    models: parakeetModels,
                    runtime: runtime,
                    speakerEngines: { engines },
                    identifySpeakers: { true },
                    printsReady: { true },
                    drafts: drafts,
                    liveVoices: { [alex] },
                    automaticallyNameVoices: { true }
                ))
            },
            pressure: PrecomputePressure(
                isAppActive: { true },
                thermalState: { .nominal },
                availableMemory: { availMem.withLock { $0 } },
                isLowPowerModeEnabled: { false },
                physicalMemory: { 6 << 30 }
            ),
            safetyMarginFrames: 4_800,
            onLiveWords: { _, words, _ in liveWords.withLock { $0 = words } }
        )

        await pre.runOnce(noteID: note.id, captureURL: cafURL)

        #expect(engines.diarizerOpens.withLock { $0 } == 1, "Sortformer should still run above 400 MiB")
        #expect(engines.printCalls.withLock { $0 } == 0, "CAM++ must be shed when headroom drops below 200 MiB")
        let emitted = liveWords.withLock { $0 }
        #expect(Set(emitted.map(\.speaker)).count == 2, "Provisional Speaker 1/2 labels must be preserved when CAM++ is shed")
        #expect(drafts.current(note.id).automatic.isEmpty)
        let cp = try #require(try checkpoints.load(note.id))
        #expect(cp.speakers != nil && cp.speakers?.failed == false)
    }

    // MARK: - 3. Shedding Ladder: Sortformer Shed Second, Keeping Live ASR + Batch Stop Fallback

    @Test func sheddingLadderDropsSortformerWhenBelow400MiBAndFallsBackToBatchAtStop() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let modelsRoot = dir.appendingPathComponent("models", isDirectory: true)
        try Self.installSparseModel(ModelCatalog.parakeet, in: modelsRoot)
        let verifier = ModelVerifier()
        verifier.markVerified(ModelCatalog.parakeet, in: modelsRoot)
        let parakeetModels = ParakeetTranscriber.Models(root: modelsRoot, verifier: verifier)

        let store = try NoteStore(root: dir.appendingPathComponent("notes", isDirectory: true))
        let checkpoints = CheckpointFiles(notes: store)
        let drafts = DraftNamesStore(notes: store)
        let note = Note(title: "ShedSortformer", audioFilename: "capture.caf")
        try await store.save(note)
        let cafURL = store.audioURL(for: note)
        try Self.writeCAF(to: cafURL, pcm: Self.make48kPCM16LE(seconds: 35), finalized: true)

        // Memory drops to 300 MiB (< 400 MiB beforeDiarizerBytes) right as Parakeet finishes decoding the window.
        final class AtomicMemory: Sendable {
            private let lock = Mutex<Int64>(2 << 30)
            var value: Int64 { lock.withLock { $0 } }
            func set(_ v: Int64) { lock.withLock { $0 = v } }
        }
        let availMem = AtomicMemory()
        final class MemoryDroppingDecoder: SpeechDecoding {
            let mem: AtomicMemory
            let inner = TwoSpeakerDecoder()
            init(mem: AtomicMemory) { self.mem = mem }
            func decode(_ samples: [Float]) throws -> RecognizedTokens {
                let res = try inner.decode(samples)
                mem.set(300 << 20)
                return res
            }
        }

        let engines = RecordingSpeakerEngines()
        let alex = Self.makeSavedVoice(name: "Alex", axis: 0)
        let runtime = SpeechRuntime(makeDecoder: { _ in MemoryDroppingDecoder(mem: availMem) }, makeDetector: { _ in StubSpeechDetector() })
        let liveWords = Mutex<[DraftWord]>([])

        let pre = CAFPrefixPrecomputer(
            checkpoints: checkpoints,
            budget: NativeBudget(),
            mode: { .transcribeWhileRecording },
            engine: {
                .parakeet(.init(
                    models: parakeetModels,
                    runtime: runtime,
                    speakerEngines: { engines },
                    identifySpeakers: { true },
                    printsReady: { true },
                    drafts: drafts,
                    liveVoices: { [alex] },
                    automaticallyNameVoices: { true }
                ))
            },
            pressure: PrecomputePressure(
                isAppActive: { true },
                thermalState: { .nominal },
                availableMemory: { availMem.value },
                isLowPowerModeEnabled: { false },
                physicalMemory: { 6 << 30 }
            ),
            safetyMarginFrames: 4_800,
            onLiveWords: { _, words, _ in liveWords.withLock { $0 = words } }
        )

        await pre.runOnce(noteID: note.id, captureURL: cafURL)

        // Sortformer was shed (< 400 MiB), CAM++ did not run, yet live ASR words were still emitted & checkpointed.
        #expect(engines.diarizerOpens.withLock { $0 } == 0)
        #expect(engines.printCalls.withLock { $0 } == 0)
        #expect(!liveWords.withLock { $0 }.isEmpty, "Live ASR text must continue when Sortformer is shed")
        let cp = try #require(try checkpoints.load(note.id))
        #expect(cp.recognition != nil, "Live ASR checkpoint must remain valid for fast Stop-time tail")
        #expect(cp.speakers == nil, "Shed Sortformer must save speakers == nil so Stop falls back to full batch diarization")

        // Stop-time TranscriptionJob reuses live ASR and runs whole-file batch Sortformer + CAM++.
        let stopEngines = RecordingSpeakerEngines()
        let analyzer = StubAnalyzer(engines: stopEngines)
        let stopRuntime = SpeechRuntime(makeDecoder: { _ in TwoSpeakerDecoder() }, makeDetector: { _ in StubSpeechDetector() })
        let transcriber = ParakeetTranscriber(models: parakeetModels, runtime: stopRuntime)
        let host = StubJobHost(notes: store, savedVoices: [alex], autoName: true)
        let job = TranscriptionJob(
            notes: store,
            transcriber: transcriber,
            analyzer: analyzer,
            checkpoints: checkpoints,
            provenance: ProvenanceFiles(notes: store),
            host: host,
            clock: FixedClock(now: Date(timeIntervalSince1970: 1_700_000_000)),
            budget: NativeBudget(),
            drafts: drafts
        )
        let outcome = await job.run(
            Job(noteID: note.id, seq: 1, kind: .transcribe, language: "",
                enqueuedAt: Date(timeIntervalSince1970: 1_700_000_000), recognizer: SpeechRecognizer.parakeet.rawValue),
            stop: StopSignal(),
            events: { _ in }
        )
        #expect(outcome == .done)
        #expect(analyzer.wholeFileCalls.withLock { $0 } == 1, "Stop must deterministically fall back to batch diarization when Sortformer was shed")
        let saved = try #require(await store.note(note.id))
        #expect(saved.speakers?.contains(where: { $0.name == "Alex" }) == true)
    }

    @Test func shedSortformerPreservesBatchFallbackAcrossPressureRecoveryAndSubsequentCheckpoints() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let modelsRoot = dir.appendingPathComponent("models", isDirectory: true)
        try Self.installSparseModel(ModelCatalog.parakeet, in: modelsRoot)
        let verifier = ModelVerifier()
        verifier.markVerified(ModelCatalog.parakeet, in: modelsRoot)
        let parakeetModels = ParakeetTranscriber.Models(root: modelsRoot, verifier: verifier)

        let store = try NoteStore(root: dir.appendingPathComponent("notes", isDirectory: true))
        let checkpoints = CheckpointFiles(notes: store)
        let drafts = DraftNamesStore(notes: store)
        let note = Note(title: "ShedRecoverStop", audioFilename: "capture.caf")
        try await store.save(note)
        let cafURL = store.audioURL(for: note)

        // Pass 1: 35 s recording where memory drops below 400 MiB right as ASR finishes decoding window 1.
        let pcm35 = Self.make48kPCM16LE(seconds: 35)
        try Self.writeCAF(to: cafURL, pcm: pcm35, finalized: false)

        final class AtomicMemory: Sendable {
            private let lock = Mutex<(bytes: Int64, shouldDrop: Bool)>((2 << 30, true))
            var value: Int64 { lock.withLock(\.bytes) }
            func set(_ v: Int64) { lock.withLock { $0.bytes = v } }
            func dropOnce(to v: Int64) {
                lock.withLock { state in
                    guard state.shouldDrop else { return }
                    state.shouldDrop = false
                    state.bytes = v
                }
            }
        }
        let availMem = AtomicMemory()
        final class OneShotDroppingDecoder: SpeechDecoding {
            let mem: AtomicMemory
            let inner = TwoSpeakerDecoder()
            init(mem: AtomicMemory) { self.mem = mem }
            func decode(_ samples: [Float]) throws -> RecognizedTokens {
                let res = try inner.decode(samples)
                mem.dropOnce(to: 300 << 20)
                return res
            }
        }

        let engines = RecordingSpeakerEngines()
        let alex = Self.makeSavedVoice(name: "Alex", axis: 0)
        let runtime = SpeechRuntime(
            makeDecoder: { _ in OneShotDroppingDecoder(mem: availMem) },
            makeDetector: { _ in StubSpeechDetector() }
        )

        let pre = CAFPrefixPrecomputer(
            checkpoints: checkpoints,
            budget: NativeBudget(),
            mode: { .transcribeWhileRecording },
            engine: {
                .parakeet(.init(
                    models: parakeetModels,
                    runtime: runtime,
                    speakerEngines: { engines },
                    identifySpeakers: { true },
                    printsReady: { true },
                    drafts: drafts,
                    liveVoices: { [alex] },
                    automaticallyNameVoices: { true }
                ))
            },
            pressure: PrecomputePressure(
                isAppActive: { true },
                thermalState: { .nominal },
                availableMemory: { availMem.value },
                isLowPowerModeEnabled: { false },
                physicalMemory: { 6 << 30 }
            ),
            safetyMarginFrames: 4_800
        )

        await pre.runOnce(noteID: note.id, captureURL: cafURL)

        let cp1 = try #require(try checkpoints.load(note.id))
        #expect(cp1.recognition != nil)
        #expect(cp1.speakers == nil, "Pass 1 shed Sortformer and must save speakers == nil")
        #expect(engines.diarizerOpens.withLock { $0 } == 0)

        // Pressure recovers (2 GiB available) and recording continues to 65 s with the exact same 35 s prefix.
        availMem.set(2 << 30)
        let pcm65 = pcm35 + Self.make48kPCM16LE(seconds: 30)
        try Self.writeCAF(to: cafURL, pcm: pcm65, finalized: true)

        // Pass 2: resumes ASR from cp1 and writes a newer checkpoint covering the tail.
        await pre.runOnce(noteID: note.id, captureURL: cafURL)

        let cp2 = try #require(try checkpoints.load(note.id))
        #expect(cp2.doneMs > cp1.doneMs, "Pass 2 must resume and advance ASR past cp1")
        #expect(cp2.speakers == nil, "Recovered pass must preserve speakers == nil rather than creating tail-only diarization")
        #expect(engines.diarizerOpens.withLock { $0 } == 0, "Must not open a fresh tail-only Sortformer after shedding")
        #expect(engines.printCalls.withLock { $0 } == 0)

        // Stop: TranscriptionJob must reuse ASR and deterministically run whole-file batch diarization.
        let stopEngines = RecordingSpeakerEngines()
        let analyzer = StubAnalyzer(engines: stopEngines)
        let stopRuntime = SpeechRuntime(makeDecoder: { _ in TwoSpeakerDecoder() }, makeDetector: { _ in StubSpeechDetector() })
        let job = TranscriptionJob(
            notes: store,
            transcriber: ParakeetTranscriber(models: parakeetModels, runtime: stopRuntime),
            analyzer: analyzer,
            checkpoints: checkpoints,
            provenance: ProvenanceFiles(notes: store),
            host: StubJobHost(notes: store, savedVoices: [alex], autoName: true),
            clock: FixedClock(now: Date(timeIntervalSince1970: 1_700_000_000)),
            budget: NativeBudget(),
            drafts: drafts
        )
        let outcome = await job.run(
            Job(noteID: note.id, seq: 1, kind: .transcribe, language: "",
                enqueuedAt: Date(timeIntervalSince1970: 1_700_000_000), recognizer: SpeechRecognizer.parakeet.rawValue),
            stop: StopSignal(),
            events: { _ in }
        )
        #expect(outcome == .done)
        #expect(analyzer.wholeFileCalls.withLock { $0 } == 1, "Stop must run whole-file batch diarization after shed -> recover -> checkpoint")
        let saved = try #require(await store.note(note.id))
        #expect(saved.speakers?.contains(where: { $0.name == "Alex" }) == true)
    }

    // MARK: - 4. 3.25 GiB Floor & Backgrounded Capture Skip Live Diarization & Live CAM++

    @Test func threeGBFloorAndBackgroundedCaptureSkipLiveDiarizationAndCAMPP() async throws {
        // Pure pressure checks.
        let threeGB = PrecomputePressure(
            isAppActive: { true },
            thermalState: { .nominal },
            availableMemory: { 2 << 30 },
            isLowPowerModeEnabled: { false },
            physicalMemory: { 2_800 << 20 }
        )
        #expect(!threeGB.allowsLiveDiarization())
        #expect(!threeGB.allowsLiveVoiceprints())

        let backgrounded = PrecomputePressure(
            isAppActive: { false },
            thermalState: { .nominal },
            availableMemory: { 2 << 30 },
            isLowPowerModeEnabled: { false },
            physicalMemory: { 6 << 30 }
        )
        #expect(!backgrounded.allowsLiveDiarization())
        #expect(!backgrounded.allowsLiveVoiceprints())

        let thermalSerious = PrecomputePressure(
            isAppActive: { true },
            thermalState: { .serious },
            availableMemory: { 2 << 30 },
            isLowPowerModeEnabled: { false },
            physicalMemory: { 6 << 30 }
        )
        #expect(!thermalSerious.allowsLiveDiarization())
        #expect(!thermalSerious.allowsLiveVoiceprints())

        let lowPower = PrecomputePressure(
            isAppActive: { true },
            thermalState: { .nominal },
            availableMemory: { 2 << 30 },
            isLowPowerModeEnabled: { true },
            physicalMemory: { 6 << 30 }
        )
        #expect(!lowPower.allowsLiveDiarization())
        #expect(!lowPower.allowsLiveVoiceprints())

        let betweenCAMAndSortformer = PrecomputePressure(
            isAppActive: { true },
            thermalState: { .fair },
            availableMemory: { 300 << 20 },
            isLowPowerModeEnabled: { false },
            physicalMemory: { 6 << 30 }
        )
        #expect(betweenCAMAndSortformer.allowsLiveVoiceprints())
        #expect(!betweenCAMAndSortformer.allowsLiveDiarization())

        // End-to-end: Parakeet precompute on < 3.25 GiB RAM never opens diarizer or CAM++.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let modelsRoot = dir.appendingPathComponent("models", isDirectory: true)
        try Self.installSparseModel(ModelCatalog.parakeet, in: modelsRoot)
        let verifier = ModelVerifier()
        verifier.markVerified(ModelCatalog.parakeet, in: modelsRoot)
        let parakeetModels = ParakeetTranscriber.Models(root: modelsRoot, verifier: verifier)

        let store = try NoteStore(root: dir.appendingPathComponent("notes", isDirectory: true))
        let checkpoints = CheckpointFiles(notes: store)
        let note = Note(title: "ThreeGBFloor", audioFilename: "capture.caf")
        try await store.save(note)
        let cafURL = store.audioURL(for: note)
        try Self.writeCAF(to: cafURL, pcm: Self.make48kPCM16LE(seconds: 35), finalized: false)

        let engines = RecordingSpeakerEngines()
        let runtime = SpeechRuntime(makeDecoder: { _ in TwoSpeakerDecoder() }, makeDetector: { _ in StubSpeechDetector() })

        for pressure in [threeGB, backgrounded] {
            let pre = CAFPrefixPrecomputer(
                checkpoints: checkpoints,
                budget: NativeBudget(),
                mode: { .transcribeWhileRecording },
                engine: {
                    .parakeet(.init(
                        models: parakeetModels,
                        runtime: runtime,
                        speakerEngines: { engines },
                        identifySpeakers: { true },
                        printsReady: { true }
                    ))
                },
                pressure: pressure,
                safetyMarginFrames: 4_800
            )
            await pre.runOnce(noteID: note.id, captureURL: cafURL)
        }
        #expect(engines.diarizerOpens.withLock { $0 } == 0)
        #expect(engines.printCalls.withLock { $0 } == 0)
    }

    // MARK: - 5. Stop-Time Finalization Parity (Live Precompute Reuse vs Fresh AfterStop)

    @Test func stopTimeFinalizationReusesLiveSpeakersAndMatchesAfterStopParity() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let modelsRoot = dir.appendingPathComponent("models", isDirectory: true)
        try Self.installSparseModel(ModelCatalog.parakeet, in: modelsRoot)
        let verifier = ModelVerifier()
        verifier.markVerified(ModelCatalog.parakeet, in: modelsRoot)
        let parakeetModels = ParakeetTranscriber.Models(root: modelsRoot, verifier: verifier)

        let store = try NoteStore(root: dir.appendingPathComponent("notes", isDirectory: true))
        let checkpoints = CheckpointFiles(notes: store)
        let drafts = DraftNamesStore(notes: store)
        let pcm = Self.make48kPCM16LE(seconds: 35)
        let alex = Self.makeSavedVoice(name: "Alex", axis: 0)

        // Note A: live precompute with Sortformer + CAM++, then Stop-time TranscriptionJob.
        let liveNote = Note(title: "LivePath", audioFilename: "capture.caf")
        try await store.save(liveNote)
        let liveURL = store.audioURL(for: liveNote)
        try Self.writeCAF(to: liveURL, pcm: pcm, finalized: true)

        let preEngines = RecordingSpeakerEngines()
        let runtime = SpeechRuntime(makeDecoder: { _ in TwoSpeakerDecoder() }, makeDetector: { _ in StubSpeechDetector() })
        let pre = CAFPrefixPrecomputer(
            checkpoints: checkpoints,
            budget: NativeBudget(),
            mode: { .transcribeWhileRecording },
            engine: {
                .parakeet(.init(
                    models: parakeetModels,
                    runtime: runtime,
                    speakerEngines: { preEngines },
                    identifySpeakers: { true },
                    printsReady: { true },
                    drafts: drafts,
                    liveVoices: { [alex] },
                    automaticallyNameVoices: { true }
                ))
            },
            pressure: PrecomputePressure(
                isAppActive: { true },
                thermalState: { .nominal },
                availableMemory: { 2 << 30 },
                isLowPowerModeEnabled: { false },
                physicalMemory: { 6 << 30 }
            ),
            safetyMarginFrames: 4_800
        )
        await pre.runOnce(noteID: liveNote.id, captureURL: liveURL)
        #expect(pre.hasPrecomputeCheckpoint(for: liveNote.id))

        let stopEngines = RecordingSpeakerEngines()
        let liveAnalyzer = StubAnalyzer(engines: stopEngines)
        let liveHost = StubJobHost(notes: store, savedVoices: [alex], autoName: true)
        let liveJob = TranscriptionJob(
            notes: store,
            transcriber: ParakeetTranscriber(models: parakeetModels, runtime: runtime),
            analyzer: liveAnalyzer,
            checkpoints: checkpoints,
            provenance: ProvenanceFiles(notes: store),
            host: liveHost,
            clock: FixedClock(now: Date(timeIntervalSince1970: 1_700_000_000)),
            budget: NativeBudget(),
            drafts: drafts
        )
        let liveOutcome = await liveJob.run(
            Job(noteID: liveNote.id, seq: 1, kind: .transcribe, language: "",
                enqueuedAt: Date(timeIntervalSince1970: 1_700_000_000), recognizer: SpeechRecognizer.parakeet.rawValue),
            stop: StopSignal(),
            events: { _ in }
        )
        #expect(liveOutcome == .done)
        #expect(liveAnalyzer.wholeFileCalls.withLock { $0 } == 0, "Uninterrupted live Sortformer must be reused at Stop without full batch rerun")

        // Note B: fresh afterStop run with no precompute.
        let batchNote = Note(title: "BatchPath", audioFilename: "capture.caf")
        try await store.save(batchNote)
        let batchURL = store.audioURL(for: batchNote)
        try Self.writeCAF(to: batchURL, pcm: pcm, finalized: true)

        let batchEngines = RecordingSpeakerEngines()
        let batchAnalyzer = StubAnalyzer(engines: batchEngines)
        let batchHost = StubJobHost(notes: store, savedVoices: [alex], autoName: true)
        let batchJob = TranscriptionJob(
            notes: store,
            transcriber: ParakeetTranscriber(models: parakeetModels, runtime: runtime),
            analyzer: batchAnalyzer,
            checkpoints: checkpoints,
            provenance: ProvenanceFiles(notes: store),
            host: batchHost,
            clock: FixedClock(now: Date(timeIntervalSince1970: 1_700_000_000)),
            budget: NativeBudget(),
            drafts: drafts
        )
        let batchOutcome = await batchJob.run(
            Job(noteID: batchNote.id, seq: 2, kind: .transcribe, language: "",
                enqueuedAt: Date(timeIntervalSince1970: 1_700_000_000), recognizer: SpeechRecognizer.parakeet.rawValue),
            stop: StopSignal(),
            events: { _ in }
        )
        #expect(batchOutcome == .done)

        let finalLive = try #require(await store.note(liveNote.id))
        let finalBatch = try #require(await store.note(batchNote.id))
        #expect(finalLive.transcript.map(\.text) == finalBatch.transcript.map(\.text))
        #expect(finalLive.speakers?.map(\.name) == finalBatch.speakers?.map(\.name))
        #expect(finalLive.speakers?.contains(where: { $0.name == "Alex" }) == true)
    }
}
