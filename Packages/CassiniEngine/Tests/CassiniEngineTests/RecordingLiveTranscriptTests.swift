import Foundation
import Testing
import CassiniNotebook
@testable import CassiniEngine

@MainActor @Suite struct RecordingLiveTranscriptTests {
    private final class StubPermission: MicrophonePermission {
        var access: MicrophoneAccess = .granted
        func request() async -> Bool { access == .granted }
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
}
