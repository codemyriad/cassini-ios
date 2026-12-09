import CassiniCore
import CassiniEngine
import CassiniNotebook
import CassiniWhistle
import Foundation
import Synchronization
import Testing
@testable import CassiniInference

/// Deterministic, event-gated tests (D88: zero fixed sleeps) for D-1336:
/// - Thermal, Low Power Mode, D75.1 3 GB RAM floor, and available-memory headroom guards.
/// - Live closed-segment word emission (`onLiveWords`).
/// - Pause under thermal/Low Power Mode releasing `NativeBudget`, followed by lossless resume from checkpoint
///   with zero dropped segments.
/// - Monotonic generation coordination preventing stale wakeups after `stop(noteID:)` or `preempt()`.
@Suite(.serialized) struct LiveTranscriptionGuardTests {
    private final class EventGate: Sendable {
        private let lock = Mutex<(signaled: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

        func signal() {
            let waiters: [CheckedContinuation<Void, Never>] = lock.withLock { s in
                if s.signaled { return [] }
                s.signaled = true
                let list = s.waiters
                s.waiters.removeAll()
                return list
            }
            for cont in waiters { cont.resume() }
        }

        func wait() async {
            await withCheckedContinuation { cont in
                let ready: Bool = lock.withLock { s in
                    if s.signaled { return true }
                    s.waiters.append(cont)
                    return false
                }
                if ready { cont.resume() }
            }
        }
    }

    private static func make48kPCM16LE(seconds: Int, startSecond: Int = 0) -> Data {
        let rate = 48_000
        let totalFrames = seconds * rate
        var data = Data(capacity: totalFrames * 2)
        for offset in 0..<seconds {
            let sec = startSecond + offset
            let amp = Double(min(sec + 5, 50)) / 100.0 * 0.5
            for f in 0..<rate {
                let sampleDouble: Double
                if f >= rate / 4 && f < rate * 11 / 20 {
                    let phase = 2.0 * Double.pi * 1_000.0 * Double(f) / Double(rate)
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

    private static func appendCAF(to url: URL, extraPCM: Data) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: extraPCM)
    }

    private static func appendBE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func deterministicWhistleBackend(
        onPrepare: (@Sendable () -> Void)? = nil,
        onTranscribe: (@Sendable () -> Void)? = nil
    ) -> WhistleSessionBackend {
        let zeroVADState: WhistleVAD.State = {
            let filterData = try! JSONEncoder().encode(SpeechInputFilter())
            let filterJSON = String(decoding: filterData, as: UTF8.self)
            let json = #"{"filter":\#(filterJSON),"recurrent":[0]}"#
            return try! JSONDecoder().decode(WhistleVAD.State.self, from: Data(json.utf8))
        }()
        return WhistleSessionBackend(
            makeVAD: { _ in
                WhistleSessionBackend.VADHandle(
                    probability: { frame in
                        let peak = frame.map(abs).max() ?? 0
                        return peak >= 0.01 ? 0.9 : 0.05
                    },
                    state: { zeroVADState },
                    restore: { _ in }
                )
            },
            prepare: { _, _ in onPrepare?() },
            transcribe: { samples, _, _, submitted, resultReady in
                submitted?()
                onTranscribe?()
                let dur = Double(samples.count) / 16_000.0
                let peakBucket = Int(((samples.map(abs).max() ?? 0) * 1000).rounded())
                let text = "seg\(samples.count)_\(peakBucket)"
                let end = max(0.1, dur - 0.05)
                let json = #"{"text":"\#(text)","language":"en","words":[{"word":"\#(text)","start":0.05,"end":\#(end),"probability":0.99}]}"#
                let res = try WhistleResult.parse(Data(json.utf8), samples: samples.count)
                await resultReady?()
                return res
            },
            close: { true }
        )
    }

    // MARK: - 1. Resource / Thermal / Low Power / Physical RAM Floor Guard

    @Test func precomputePressureRespectsThermalLowPowerMemoryAndPhysicalFloor() {
        let nominal = PrecomputePressure(
            isAppActive: { true },
            thermalState: { .nominal },
            availableMemory: { 2 << 30 },
            hasForegroundSavedJob: { false },
            isLowPowerModeEnabled: { false },
            physicalMemory: { 4 << 30 }
        )
        #expect(nominal.yieldReason(minMemoryBytes: Int64(WhistleCapability.loadHeadroom)) == nil)
        #expect(nominal.yieldReason(minMemoryBytes: ParakeetMemory.beforeLoadBytes,
                                    minPhysicalMemoryBytes: SpeechCapability.minimumPhysicalMemory) == nil)

        // Fair thermal state stays permitted; serious and critical pause live preview.
        var fair = nominal
        fair.thermalState = { .fair }
        #expect(fair.yieldReason() == nil)

        var serious = nominal
        serious.thermalState = { .serious }
        #expect(serious.yieldReason() == .thermal)

        var critical = nominal
        critical.thermalState = { .critical }
        #expect(critical.yieldReason() == .thermal)

        // Low Power Mode pauses live preview.
        var lowPower = nominal
        lowPower.isLowPowerModeEnabled = { true }
        #expect(lowPower.yieldReason() == .lowPowerMode)

        // D75.1 3 GB RAM floor: 3 GB device (~2.8 GiB reported) allows Whistle, denies Parakeet; < 2 GiB denies all.
        var threeGB = nominal
        threeGB.physicalMemory = { 2_800 << 20 }
        #expect(threeGB.yieldReason(minMemoryBytes: Int64(WhistleCapability.loadHeadroom),
                                    minPhysicalMemoryBytes: PrecomputePressure.minimumPhysicalMemoryBytes) == nil)
        #expect(threeGB.yieldReason(minMemoryBytes: ParakeetMemory.beforeLoadBytes,
                                    minPhysicalMemoryBytes: SpeechCapability.minimumPhysicalMemory) == .physicalMemoryFloor)

        var subFloor = nominal
        subFloor.physicalMemory = { 1_500 << 20 }
        #expect(subFloor.yieldReason() == .physicalMemoryFloor)

        // Available memory headroom, backgrounding, and foreground saved job.
        var lowHeadroom = nominal
        lowHeadroom.availableMemory = { 128 << 20 }
        #expect(lowHeadroom.yieldReason(minMemoryBytes: Int64(WhistleCapability.loadHeadroom)) == .lowMemoryHeadroom)

        var backgrounded = nominal
        backgrounded.isAppActive = { false }
        #expect(backgrounded.yieldReason() == .backgrounded)

        var foregroundJob = nominal
        foregroundJob.hasForegroundSavedJob = { true }
        #expect(foregroundJob.yieldReason() == .foregroundJob)
    }

    // MARK: - 2. Thermal Pause & Resume With Zero Dropped Segments

    @Test func whistleLiveTranscriptionPausesUnderThermalAndResumesWithoutDroppingSegments() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try NoteStore(root: dir.appendingPathComponent("notes", isDirectory: true))
        let checkpoints = CheckpointFiles(notes: store)
        let capability = WhistleCapability(arm64: true, operatingSystemSupported: true, cpuSupported: true,
                                           bundleVerified: true, pipelineAccepted: true, deviceAccepted: true)

        // First compute the exact reference words over a 12 s CAF in a single uninterrupted pass.
        let fullPCM = Self.make48kPCM16LE(seconds: 12)
        let refNote = Note(title: "Reference", audioFilename: "capture.caf")
        try await store.save(refNote)
        let refURL = store.audioURL(for: refNote)
        try Self.writeCAF(to: refURL, pcm: fullPCM, finalized: false)
        let refWords = Mutex<[DraftWord]>([])
        let refPre = CAFPrefixPrecomputer(
            checkpoints: checkpoints,
            budget: NativeBudget(),
            mode: { .transcribeWhileRecording },
            engine: { .whistle(.init(acceptance: { capability }, backend: Self.deterministicWhistleBackend(), skipBundleVerification: true)) },
            pressure: PrecomputePressure(isAppActive: { true }, thermalState: { .nominal }, availableMemory: { 2 << 30 },
                                         isLowPowerModeEnabled: { false }, physicalMemory: { 4 << 30 }),
            safetyMarginFrames: 4_800,
            onLiveWords: { _, words in refWords.withLock { $0 = words } }
        )
        await refPre.runOnce(noteID: refNote.id, captureURL: refURL)
        let expectedWords = refWords.withLock { $0 }
        #expect(expectedWords.count >= 6, "Expected deterministic reference to emit multiple closed VAD segments")

        // Now run live continuous mode on a growing CAF: start with 6 s, trigger thermal .serious after >= 3 words,
        // append the remaining 6 s while paused, clear thermal, wake, and verify every segment is recovered cleanly.
        let note = Note(title: "LivePauseResume", audioFilename: "capture.caf")
        try await store.save(note)
        let cafURL = store.audioURL(for: note)
        let firstHalf = fullPCM.prefix(6 * 48_000 * 2)
        let secondHalf = fullPCM.dropFirst(6 * 48_000 * 2)
        try Self.writeCAF(to: cafURL, pcm: Data(firstHalf), finalized: false)

        let thermal = Mutex(ProcessInfo.ThermalState.nominal)
        let budget = NativeBudget()
        let latestWords = Mutex<[DraftWord]>([])
        let gotFirstBatch = EventGate()
        let pausedForThermal = EventGate()
        let gotAllWords = EventGate()
        let targetCount = expectedWords.count

        let pre = CAFPrefixPrecomputer(
            checkpoints: checkpoints,
            budget: budget,
            mode: { .transcribeWhileRecording },
            engine: { .whistle(.init(acceptance: { capability }, backend: Self.deterministicWhistleBackend(), skipBundleVerification: true)) },
            pressure: PrecomputePressure(
                isAppActive: { true },
                thermalState: { thermal.withLock { $0 } },
                availableMemory: { 2 << 30 },
                isLowPowerModeEnabled: { false },
                physicalMemory: { 4 << 30 }
            ),
            safetyMarginFrames: 4_800,
            pollInterval: .seconds(60),
            onLiveWords: { _, words in
                latestWords.withLock { $0 = words }
                if words.count >= 3 { gotFirstBatch.signal() }
                if words.count >= targetCount { gotAllWords.signal() }
            },
            onPressureStateChanged: { _, reason in
                if reason == .thermal { pausedForThermal.signal() }
            }
        )

        pre.start(noteID: note.id, captureURL: cafURL)
        await gotFirstBatch.wait()

        // Trigger thermal pressure and wake the follower so it yields immediately.
        thermal.withLock { $0 = .serious }
        pre.wake()
        await pausedForThermal.wait()

        // While paused under thermal pressure, NativeBudget MUST be released.
        #expect(budget.tryAcquire(), "NativeBudget must be released while paused for thermal pressure")
        budget.release()

        // Audio capture continues unaffected while live preview is paused.
        try Self.appendCAF(to: cafURL, extraPCM: Data(secondHalf))

        // Thermal pressure clears -> wake follower -> resumes from checkpoint with zero dropped segments.
        thermal.withLock { $0 = .nominal }
        pre.wake()
        await gotAllWords.wait()
        await pre.stop(noteID: note.id)

        let finalLiveWords = latestWords.withLock { $0 }
        #expect(finalLiveWords.map(\.text) == expectedWords.map(\.text),
                "Thermal pause and resume must preserve every closed VAD segment without drops")
        #expect(finalLiveWords.map(\.startMs) == expectedWords.map(\.startMs))
    }

    // MARK: - 3. Low Power Mode Deferral & Automatic Resume

    @Test func whistleLiveTranscriptionDefersUnderLowPowerModeAndStartsWhenCleared() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try NoteStore(root: dir.appendingPathComponent("notes", isDirectory: true))
        let checkpoints = CheckpointFiles(notes: store)
        let capability = WhistleCapability(arm64: true, operatingSystemSupported: true, cpuSupported: true,
                                           bundleVerified: true, pipelineAccepted: true, deviceAccepted: true)

        let note = Note(title: "LowPowerLive", audioFilename: "capture.caf")
        try await store.save(note)
        let cafURL = store.audioURL(for: note)
        try Self.writeCAF(to: cafURL, pcm: Self.make48kPCM16LE(seconds: 6), finalized: false)

        let lowPower = Mutex(true)
        let prepareCalls = Mutex(0)
        let pausedGate = EventGate()
        let liveWordsGate = EventGate()
        let collectedWords = Mutex<[DraftWord]>([])

        let pre = CAFPrefixPrecomputer(
            checkpoints: checkpoints,
            budget: NativeBudget(),
            mode: { .transcribeWhileRecording },
            engine: {
                .whistle(.init(
                    acceptance: { capability },
                    backend: Self.deterministicWhistleBackend(onPrepare: { prepareCalls.withLock { $0 += 1 } }),
                    skipBundleVerification: true
                ))
            },
            pressure: PrecomputePressure(
                isAppActive: { true },
                thermalState: { .nominal },
                availableMemory: { 2 << 30 },
                isLowPowerModeEnabled: { lowPower.withLock { $0 } },
                physicalMemory: { 4 << 30 }
            ),
            safetyMarginFrames: 4_800,
            pollInterval: .seconds(60),
            onLiveWords: { _, words in
                collectedWords.withLock { $0 = words }
                if !words.isEmpty { liveWordsGate.signal() }
            },
            onPressureStateChanged: { _, reason in
                if reason == .lowPowerMode { pausedGate.signal() }
            }
        )

        pre.start(noteID: note.id, captureURL: cafURL)
        await pausedGate.wait()
        #expect(prepareCalls.withLock { $0 } == 0, "Low Power Mode must not allocate native models while deferred")

        lowPower.withLock { $0 = false }
        pre.wake()
        await liveWordsGate.wait()
        await pre.stop(noteID: note.id)

        #expect(prepareCalls.withLock { $0 } == 1)
        #expect(!collectedWords.withLock { $0 }.isEmpty)
    }

    // MARK: - 4. Generation Guard Against Stale Wakeup After Stop / Preempt

    @Test func stopAndPreemptGenerationPreventStaleWakeupFromRestarting() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try NoteStore(root: dir.appendingPathComponent("notes", isDirectory: true))
        let checkpoints = CheckpointFiles(notes: store)
        let capability = WhistleCapability(arm64: true, operatingSystemSupported: true, cpuSupported: true,
                                           bundleVerified: true, pipelineAccepted: true, deviceAccepted: true)

        let note = Note(title: "StopRace", audioFilename: "capture.caf")
        try await store.save(note)
        let cafURL = store.audioURL(for: note)
        try Self.writeCAF(to: cafURL, pcm: Self.make48kPCM16LE(seconds: 6), finalized: false)

        let transcribeCount = Mutex(0)
        let gotWords = EventGate()

        let pre = CAFPrefixPrecomputer(
            checkpoints: checkpoints,
            budget: NativeBudget(),
            mode: { .transcribeWhileRecording },
            engine: {
                .whistle(.init(
                    acceptance: { capability },
                    backend: Self.deterministicWhistleBackend(onTranscribe: { transcribeCount.withLock { $0 += 1 } }),
                    skipBundleVerification: true
                ))
            },
            pressure: PrecomputePressure(
                isAppActive: { true },
                thermalState: { .nominal },
                availableMemory: { 2 << 30 },
                isLowPowerModeEnabled: { false },
                physicalMemory: { 4 << 30 }
            ),
            safetyMarginFrames: 4_800,
            pollInterval: .seconds(60),
            onLiveWords: { _, words in
                if !words.isEmpty { gotWords.signal() }
            }
        )

        pre.start(noteID: note.id, captureURL: cafURL)
        await gotWords.wait()
        await pre.stop(noteID: note.id)

        let countAfterStop = transcribeCount.withLock { $0 }
        try Self.appendCAF(to: cafURL, extraPCM: Self.make48kPCM16LE(seconds: 4, startSecond: 6))
        // Stale thermal/power wakeups after stop must never restart the follower.
        pre.wake()
        await pre.preempt()
        pre.wake()

        #expect(transcribeCount.withLock { $0 } == countAfterStop,
                "Stale wakeups after stop/preempt must never restart live transcription")
    }
}
