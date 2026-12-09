import Foundation
import Observation
import CassiniNotebook

/// Live transcript state shown on the Recording screen ("Transcript so far") during active recording.
///
/// - Monotonic per `noteID`: a pressure pause/resume or checkpoint reload never shrinks already-shown words.
/// - Off-main-actor assembly: `NoteTranscripts.draft(...)` runs in a `@concurrent` task keyed on `(noteID, words)`
///   so waveform ticks and 1 Hz duration updates never rebuild turns on `@MainActor`.
/// - Stale updates from an earlier recording or superseded build task are ignored via `noteID` and `generation`.
@MainActor @Observable
public final class RecordingLiveTranscript {
    public private(set) var noteID: UUID?
    public private(set) var words: [DraftWord] = []
    public private(set) var transcript: NoteTranscript = .empty
    /// True while recording-time live transcription is paused for thermal, Low Power Mode, or memory pressure.
    public private(set) var pausedForPressure = false

    @ObservationIgnored private var buildTask: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0

    public init() {}

    public var isEmpty: Bool { words.isEmpty }

    /// Binds this board to `noteID`, clearing any state left over from a different recording.
    public func begin(noteID: UUID) {
        guard self.noteID != noteID else { return }
        buildTask?.cancel()
        buildTask = nil
        generation &+= 1
        self.noteID = noteID
        words = []
        transcript = .empty
        pausedForPressure = false
    }

    /// Publishes an updated snapshot of closed-segment words for `noteID`.
    /// Ignores updates belonging to another recording and never shrinks the current word list.
    public func update(noteID: UUID, words next: [DraftWord]) {
        if self.noteID == nil {
            self.noteID = noteID
        }
        guard self.noteID == noteID else { return }
        guard next.count >= words.count else { return }
        guard next != words else { return }
        words = next
        if next.isEmpty {
            buildTask?.cancel()
            buildTask = nil
            generation &+= 1
            transcript = .empty
            return
        }
        generation &+= 1
        let gen = generation
        buildTask?.cancel()
        buildTask = Task { [weak self] in
            let built = await Self.buildDraft(next)
            guard !Task.isCancelled, let self, self.generation == gen, self.noteID == noteID else { return }
            self.transcript = built
        }
    }

    /// Records whether live transcription is temporarily paused due to thermal, Low Power Mode, or memory pressure.
    public func setPausedForPressure(_ paused: Bool, for noteID: UUID) {
        guard self.noteID == noteID else { return }
        if pausedForPressure != paused {
            pausedForPressure = paused
        }
    }

    /// Clears all live transcript state and cancels any pending off-main-actor build.
    public func clear() {
        buildTask?.cancel()
        buildTask = nil
        generation &+= 1
        noteID = nil
        words = []
        transcript = .empty
        pausedForPressure = false
    }

    /// Waits for any in-flight off-main-actor draft assembly to finish (used by deterministic tests).
    public func settle() async {
        await buildTask?.value
    }

    @concurrent private static func buildDraft(_ words: [DraftWord]) async -> NoteTranscript {
        NoteTranscripts.draft(words, tentativeFromMs: nil)
    }
}
