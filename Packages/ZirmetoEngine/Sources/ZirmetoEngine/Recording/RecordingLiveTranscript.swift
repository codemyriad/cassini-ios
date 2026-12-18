import Foundation
import Observation
import ZirmetoNotebook

/// Live transcript state shown on the Recording screen ("Transcript so far") during active recording.
///
/// - Monotonic per `noteID`: a pressure pause/resume or checkpoint reload never shrinks already-shown words.
/// - Off-main-actor assembly: `DraftView.build(...)` + `NoteTranscripts.draft(...)` run in a `@concurrent` task keyed
///   on `(noteID, words, draftNames)` so waveform ticks and 1 Hz duration updates never rebuild turns on `@MainActor`,
///   and opportunistic live CAM++ voiceprint matches retroactively relabel provisional `Speaker n` headers in place.
/// - Stale updates from an earlier recording or superseded build task are ignored via `noteID` and `generation`.
@MainActor @Observable
public final class RecordingLiveTranscript {
    public private(set) var noteID: UUID?
    public private(set) var words: [DraftWord] = []
    public private(set) var draftNames: DraftNames = .empty
    public private(set) var transcript: NoteTranscript = .empty
    /// True while recording-time live transcription is paused for thermal, Low Power Mode, or memory pressure.
    public private(set) var pausedForPressure = false

    @ObservationIgnored private let drafts: DraftNamesStore?
    @ObservationIgnored private var namesTask: Task<Void, Never>?
    @ObservationIgnored private var buildTask: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var liveRecognizer: SpeechRecognizer?

    public init(drafts: DraftNamesStore? = nil) {
        self.drafts = drafts
    }

    public var isEmpty: Bool { words.isEmpty }

    /// Binds this board to `noteID`, clearing any state left over from a different recording.
    public func begin(noteID: UUID) {
        guard self.noteID != noteID else { return }
        stopObservingDraftNames()
        buildTask?.cancel()
        buildTask = nil
        generation &+= 1
        self.noteID = noteID
        liveRecognizer = nil
        words = []
        draftNames = .empty
        transcript = .empty
        pausedForPressure = false
        startObservingDraftNames(for: noteID)
    }

    /// Word counts are comparable only within one model. A replacement model
    /// may produce fewer words, even after processing more of the recording.
    public func selectRecognizer(_ recognizer: SpeechRecognizer) {
        guard noteID != nil, liveRecognizer != recognizer else { return }
        liveRecognizer = recognizer
        buildTask?.cancel()
        buildTask = nil
        generation &+= 1
        words = []
        transcript = .empty
        pausedForPressure = false
    }

    /// Ignore older recordings, previous recognizers and shorter snapshots of the same draft.
    public func update(noteID: UUID, words next: [DraftWord], recognizer: SpeechRecognizer? = nil) {
        if self.noteID == nil {
            self.noteID = noteID
            startObservingDraftNames(for: noteID)
        }
        guard self.noteID == noteID else { return }
        if let recognizer {
            guard liveRecognizer == nil || liveRecognizer == recognizer else { return }
            liveRecognizer = recognizer
        }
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
        rebuild(noteID: noteID, words: next, names: draftNames)
    }

    /// Publishes updated live speaker names (e.g. from opportunistic CAM++ `LiveMatching`) for `noteID`.
    /// Retroactively relabels existing turns off the main actor while keeping stable `NoteTurn.id` values.
    public func update(noteID: UUID, names next: DraftNames) {
        guard self.noteID == noteID else { return }
        guard next != draftNames else { return }
        draftNames = next
        guard !words.isEmpty else { return }
        rebuild(noteID: noteID, words: words, names: next)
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
        stopObservingDraftNames()
        buildTask?.cancel()
        buildTask = nil
        generation &+= 1
        noteID = nil
        liveRecognizer = nil
        words = []
        draftNames = .empty
        transcript = .empty
        pausedForPressure = false
    }

    /// Waits for any in-flight off-main-actor draft assembly to finish (used by deterministic tests).
    public func settle() async {
        while let task = buildTask {
            await task.value
            if buildTask == task { break }
        }
    }

    private func startObservingDraftNames(for noteID: UUID) {
        stopObservingDraftNames()
        guard let drafts else { return }
        // Run subscription setup (`drafts.changes`, which acquires the store's filesystem lock and decodes
        // `names.json`) and stream iteration off `@MainActor`, forwarding snapshots asynchronously.
        namesTask = Task.detached(priority: .utility) { [weak self] in
            for await names in drafts.changes(noteID) {
                guard !Task.isCancelled else { break }
                let stillActive = await MainActor.run { [weak self] () -> Bool in
                    guard let self, self.noteID == noteID else { return false }
                    self.update(noteID: noteID, names: names)
                    return true
                }
                guard stillActive else { break }
            }
        }
    }

    private func stopObservingDraftNames() {
        guard let task = namesTask else { return }
        namesTask = nil
        // Cancel off `@MainActor` so `AsyncStream`'s `onTermination` handler (which acquires the store's
        // filesystem lock) never blocks the UI thread during recording switches or teardown.
        Task.detached(priority: .utility) {
            task.cancel()
        }
    }

    private func rebuild(noteID: UUID, words: [DraftWord], names: DraftNames) {
        generation &+= 1
        let gen = generation
        buildTask?.cancel()
        buildTask = Task { [weak self] in
            let built = await Self.buildDraft(words, names: names)
            guard !Task.isCancelled, let self, self.generation == gen, self.noteID == noteID else { return }
            self.transcript = built
            self.buildTask = nil
        }
    }

    @concurrent private static func buildDraft(_ words: [DraftWord], names: DraftNames) async -> NoteTranscript {
        let view = DraftView.build(
            DraftState(words: words, tentativeFromMs: .max, namingOpen: false),
            names: names,
            voiceNames: [:]
        )
        return NoteTranscripts.draft(
            view.words,
            tentativeFromMs: nil,
            labels: view.labels,
            automatic: view.automatic,
            suggestions: [],
            colourIndices: view.colourIndices,
            provenance: view.provenance
        )
    }
}
