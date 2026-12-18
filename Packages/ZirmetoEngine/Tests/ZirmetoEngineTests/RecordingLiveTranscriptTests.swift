import Foundation
import Testing
import ZirmetoNotebook
@testable import ZirmetoEngine

@MainActor @Suite struct RecordingLiveTranscriptTests {
    private final class StubPermission: MicrophonePermission {
        var access: MicrophoneAccess = .granted
        func request() async -> Bool { access == .granted }
    }

    @Test func changingModelsAcceptsAShorterDraftAndIgnoresLateWordsFromTheOldModel() async {
        let board = RecordingLiveTranscript(), id = UUID()
        let old = [DraftWord(speaker: "", startMs: 0, endMs: 100, text: "Uh"),
                   DraftWord(speaker: "", startMs: 100, endMs: 400, text: "Hello")]
        let new = [DraftWord(speaker: "", startMs: 0, endMs: 400, text: "Hello.")]
        board.begin(noteID: id)
        board.update(noteID: id, words: old, recognizer: .whistle)
        board.selectRecognizer(.whistle)
        #expect(board.words == old)
        board.selectRecognizer(.cohereNano)
        #expect(board.isEmpty)
        board.update(noteID: id, words: new, recognizer: .cohereNano)
        board.update(noteID: id, words: old, recognizer: .whistle)
        await board.settle()
        #expect(board.words == new)
        #expect(board.transcript.turns.map(\.text) == ["Hello."])
    }

    @Test func liveTranscriptIsMonotonicPerNoteAndBuildsDraftOffMainActor() async {
        let board = RecordingLiveTranscript()
        let firstID = UUID()
        let secondID = UUID()

        board.begin(noteID: firstID)
        #expect(board.isEmpty)
        #expect(board.transcript.isEmpty)

        let w1 = [
            DraftWord(speaker: "", startMs: 0, endMs: 400, text: "Hello"),
            DraftWord(speaker: "", startMs: 450, endMs: 900, text: "world")
        ]
        board.update(noteID: firstID, words: w1)
        await board.settle()
        #expect(board.words == w1)
        #expect(!board.transcript.isEmpty)
        #expect(board.transcript.turns.map(\.text).joined(separator: " ").contains("Hello world"))

        // Monotonic guard: a shorter update for the same note must never shrink the live board.
        board.update(noteID: firstID, words: [w1[0]])
        await board.settle()
        #expect(board.words == w1)

        // Note isolation: updates for another note must be ignored while bound to `firstID`.
        let other = [
            DraftWord(speaker: "", startMs: 0, endMs: 300, text: "Other"),
            DraftWord(speaker: "", startMs: 350, endMs: 700, text: "recording"),
            DraftWord(speaker: "", startMs: 750, endMs: 1_100, text: "words")
        ]
        board.update(noteID: secondID, words: other)
        await board.settle()
        #expect(board.noteID == firstID)
        #expect(board.words == w1)

        // Pressure flag toggles cleanly without clearing already-shown live words.
        board.setPausedForPressure(true, for: firstID)
        #expect(board.pausedForPressure)
        #expect(board.words == w1)
        board.setPausedForPressure(false, for: firstID)
        #expect(!board.pausedForPressure)

        // Switching to a new recording resets cleanly.
        board.begin(noteID: secondID)
        #expect(board.noteID == secondID)
        #expect(board.isEmpty)
        #expect(board.transcript.isEmpty)
        #expect(!board.pausedForPressure)
    }

    @Test func recordingScreenPreservesLiveTranscriptAcrossPauseAndSavingAndClearsOnNextStart() async throws {
        let h = try RecordingHarness()
        defer { h.tearDown() }
        let controller = RecordingController(parts: .init(
            ready: {}, notes: h.notes, capture: h.capture, storage: h.storage, audio: h.audio,
            settings: h.settings, handoff: h.handoff, clock: h.clock, defaultTitle: { _ in "Voice note" }
        ))
        let live = RecordingLiveTranscript()
        let screen = RecordingScreenModel(
            controller: controller,
            ports: .init(permission: StubPermission(), modelsMissing: { false }, askNotificationsOnce: {}),
            liveTranscript: live
        )

        await screen.enter()
        await controller.operations?.value
        let noteID = try #require(controller.state.activeRecording?.noteID)
        #expect(live.noteID == noteID)

        let words = [
            DraftWord(speaker: "", startMs: 250, endMs: 550, text: "Good"),
            DraftWord(speaker: "", startMs: 600, endMs: 950, text: "morning")
        ]
        live.update(noteID: noteID, words: words)
        await live.settle()
        #expect(!screen.liveTranscript.transcript.isEmpty)

        // Pause and resume keep the live transcript intact.
        screen.pauseOrResume()
        #expect(screen.phase == .paused)
        #expect(screen.liveTranscript.words == words)
        screen.pauseOrResume()
        #expect(screen.phase == .recording)
        #expect(screen.liveTranscript.words == words)

        // Entering finishing (Saving) keeps the live transcript visible instead of flashing empty.
        h.capture.elapsed = 8
        screen.finish()
        #expect(screen.phase == .stopping)
        #expect(screen.liveTranscript.words == words)

        await controller.settle()

        // Starting a brand new recording clears the previous note's live transcript.
        await screen.enter()
        await controller.operations?.value
        let nextID = try #require(controller.state.activeRecording?.noteID)
        #expect(nextID != noteID)
        #expect(screen.liveTranscript.noteID == nextID)
        #expect(screen.liveTranscript.isEmpty)
        #expect(screen.liveTranscript.transcript.isEmpty)
    }

    @Test func liveTranscriptRendersProvisionalSpeakersAndRetroactivelyRelabelsOnLiveMatch() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let drafts = DraftNamesStore(root: dir, directory: { dir.appendingPathComponent($0.uuidString, isDirectory: true) })
        let noteID = UUID()
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(noteID.uuidString, isDirectory: true), withIntermediateDirectories: true)

        let board = RecordingLiveTranscript(drafts: drafts)
        board.begin(noteID: noteID)

        let spk1 = "run_1"
        let spk2 = "run_2"
        let words = [
            DraftWord(speaker: spk1, startMs: 0, endMs: 400, text: "Hello"),
            DraftWord(speaker: spk1, startMs: 450, endMs: 900, text: "everyone"),
            DraftWord(speaker: spk2, startMs: 1_200, endMs: 1_600, text: "Hi"),
            DraftWord(speaker: spk2, startMs: 1_650, endMs: 2_100, text: "there"),
            DraftWord(speaker: spk1, startMs: 2_500, endMs: 2_900, text: "Ready?")
        ]
        drafts.mutate(noteID) { $0.observingWords(words) }
        board.update(noteID: noteID, words: words)
        await board.settle()

        // Provisional state: Speaker 1 & Speaker 2 in stone tint, auto == false.
        let beforeTurns = board.transcript.turns
        try #require(beforeTurns.count == 3)
        #expect(beforeTurns[0].name == .placeholder(1, label: "Speaker 1"))
        #expect(beforeTurns[0].tint == .stone)
        #expect(!beforeTurns[0].auto)
        #expect(beforeTurns[1].name == .placeholder(2, label: "Speaker 2"))
        #expect(beforeTurns[1].tint == .stone)
        #expect(!beforeTurns[1].auto)
        #expect(beforeTurns[2].name == .placeholder(1, label: "Speaker 1"))
        let stableTurnIDs = beforeTurns.map(\.id)

        // Opportunistic CAM++ live match promotes Speaker 1 -> "Alex" retroactively.
        let alexID = UUID()
        let promoted = drafts.mutate(noteID) {
            $0.applyLive([spk1: LiveMatch(alexID, 0.85, .auto)], names: [alexID: "Alex"])
        }
        board.update(noteID: noteID, names: promoted)
        await board.settle()

        let afterTurns = board.transcript.turns
        try #require(afterTurns.count == 3)
        #expect(afterTurns.map(\.id) == stableTurnIDs, "Retroactive relabeling must keep stable turn IDs with no scroll jump")
        #expect(afterTurns[0].name == .named("Alex"))
        #expect(afterTurns[0].tint != .stone)
        #expect(afterTurns[0].auto)
        #expect(afterTurns[2].name == .named("Alex"))
        #expect(afterTurns[2].tint == afterTurns[0].tint)
        #expect(afterTurns[2].auto)
        // Speaker 2 stays provisional stone.
        #expect(afterTurns[1].name == .placeholder(2, label: "Speaker 2"))
        #expect(afterTurns[1].tint == .stone)
        #expect(!afterTurns[1].auto)

        // Forgetting the voice reverts the live auto label back to provisional Speaker 1 (stone).
        let forgotten = drafts.mutate(noteID) { $0.forgetting(alexID) }
        board.update(noteID: noteID, names: forgotten)
        await board.settle()
        #expect(board.transcript.turns[0].name == .placeholder(1, label: "Speaker 1"))
        #expect(board.transcript.turns[0].tint == .stone)
        #expect(!board.transcript.turns[0].auto)
    }

    @Test func draftNamesObservationSetupAndTeardownNeverBlockMainActorUnderStoreContention() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let drafts = DraftNamesStore(root: dir, directory: { dir.appendingPathComponent($0.uuidString, isDirectory: true) })
        let noteA = UUID()
        let noteB = UUID()
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(noteA.uuidString, isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(noteB.uuidString, isDirectory: true), withIntermediateDirectories: true)

        let spk1 = "run_1"
        let alexID = UUID()
        let words = [
            DraftWord(speaker: spk1, startMs: 0, endMs: 400, text: "Hello"),
            DraftWord(speaker: spk1, startMs: 450, endMs: 900, text: "world")
        ]

        // 1. Setup contention: hold DraftNamesStore's filesystem lock on a background thread while `begin(noteID:)`
        //    starts observing `noteA`. If subscription setup ran on `@MainActor`, this would deadlock before `setupRelease`.
        let setupLockAcquired = DispatchSemaphore(value: 0)
        let setupRelease = DispatchSemaphore(value: 0)
        let setupMutateDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            drafts.mutate(noteA) { current in
                setupLockAcquired.signal()
                setupRelease.wait()
                return current
                    .observingWords(words)
                    .applyLive([spk1: LiveMatch(alexID, 0.9, .auto)], names: [alexID: "Alex"])
            }
            setupMutateDone.signal()
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                setupLockAcquired.wait()
                cont.resume()
            }
        }

        let board = RecordingLiveTranscript(drafts: drafts)
        board.begin(noteID: noteA)
        board.update(noteID: noteA, words: words)
        #expect(board.noteID == noteA)
        #expect(board.words == words)

        // Release the store lock; the off-main-actor observer must deliver "Alex" asynchronously.
        setupRelease.signal()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                setupMutateDone.wait()
                cont.resume()
            }
        }
        while board.draftNames.automatic[spk1] != "Alex" {
            await Task.yield()
        }
        await board.settle()
        try #require(board.transcript.turns.count == 1)
        #expect(board.transcript.turns[0].name == .named("Alex"))
        #expect(board.transcript.turns[0].auto)

        // 2. Teardown contention: hold DraftNamesStore's filesystem lock again while switching recordings and clearing.
        //    If `AsyncStream.onTermination` ran on `@MainActor`, `begin(noteID: noteB)` or `clear()` would deadlock.
        let teardownLockAcquired = DispatchSemaphore(value: 0)
        let teardownRelease = DispatchSemaphore(value: 0)
        let teardownMutateDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            drafts.mutate(noteA) { current in
                teardownLockAcquired.signal()
                teardownRelease.wait()
                return current
            }
            teardownMutateDone.signal()
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                teardownLockAcquired.wait()
                cont.resume()
            }
        }

        board.begin(noteID: noteB)
        #expect(board.noteID == noteB)
        #expect(board.isEmpty)

        board.clear()
        #expect(board.noteID == nil)

        teardownRelease.signal()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                teardownMutateDone.wait()
                cont.resume()
            }
        }
    }
}
