import CassiniNotebook
import Foundation

/// Stage 2 of automatic titles (D-1488, D123): while nothing else needs the device, refines the titles Cassini gave
/// with a local model the person chose to download. Without an eligible model it does nothing, and the drafts stay.
///
/// Recording, transcription and speaker analysis come first: each stops the running refinement and waits until its
/// model is released. What is left is found again from the notes, so nothing is queued and nothing is lost.
public actor TitleRefinementService {
    private let notes: NoteStore
    private let models: @Sendable () async -> [TitleRefinementModel]
    private let isSuspended: @Sendable () -> Bool
    private let budget: NativeBudget

    private var preemptions = 0
    private var running: Task<Void, Never>?
    /// Asked to start while one was still running or stopping: it looks once more when that ends.
    private var again = false
    /// The words of the notes this launch has tried, so a title the model could not improve is not tried over and over.
    private var attempted: [UUID: [TranscriptSegment]] = [:]

    /// `isSuspended` tells whether the device cannot spare the work now: recording, in the background, hot or short
    /// of memory. Call `conditionsChanged()` when its answer may have changed.
    public init(notes: NoteStore, models: @escaping @Sendable () async -> [TitleRefinementModel],
                isSuspended: @escaping @Sendable () -> Bool, budget: NativeBudget = .shared) {
        self.notes = notes; self.models = models; self.isSuspended = isSuspended; self.budget = budget
    }

    /// Transcription or speaker analysis is about to start: returns once the model is released.
    public func beginPreemption() async {
        preemptions += 1
        await stop()
    }

    /// That work ended; a note it transcribed may have a draft to refine.
    public func endPreemption() {
        preemptions = max(0, preemptions - 1)
        start()
    }

    /// The app's state, the pressure on the device or the installed models changed.
    public func conditionsChanged() async {
        if isSuspended() { await stop() } else { start() }
    }

    /// Returns once no refinement runs.
    func settle() async { while let running { await running.value } }

    private var mayRun: Bool { preemptions == 0 && !isSuspended() }

    private func start() {
        guard mayRun else { return }
        guard running == nil else { again = true; return }
        again = false
        running = Task {
            await refineAll()
            running = nil
            if again { start() }
        }
    }

    private func stop() async {
        guard let running else { return }
        running.cancel()
        await running.value
    }

    private func refineAll() async {
        guard let model = TitleRefinementPolicy.choose(await models()), await next() != nil else { return }
        do {
            try await budget.acquire()
            defer { budget.release() }
            let backend = try await model.load()
            while mayRun, let note = await next() {
                try Task.checkCancellation()
                let title = try? await Self.refinedTitle(for: note, backend: backend, contextSize: model.contextSize)
                // A stopped generation is not an answer: the note is tried again.
                try Task.checkCancellation()
                attempted[note.id] = note.transcript
                try await notes.mutate(note.id) { current in
                    // Only for the words it was made from; a rename meanwhile is refused by `applyRefinedTitle`.
                    guard current.trashedAt == nil, current.transcript == note.transcript,
                          current.speakers == note.speakers else { return }
                    current.applyRefinedTitle(title)
                }
            }
        } catch {
            // Cancelled, not loadable or not saved: the draft stays, and the next change of conditions tries again.
        }
    }

    /// The newest note whose title is still Cassini's own and not refined.
    private func next() async -> Note? {
        await notes.all().first { note in
            note.titleSource == .meetingWindow && note.titleGeneration != .refined && note.trashedAt == nil
                && !note.isRecording && !note.transcript.isEmpty && attempted[note.id] != note.transcript
        }
    }

    static func refinedTitle(for note: Note, backend: any LocalLLMBackend, contextSize: Int) async throws -> String? {
        let compiled = transcript(of: note)
        guard !compiled.text.isEmpty else { return nil }
        // No summary is stored on iOS yet, so the sketch of the transcript takes its place.
        return try await LocalLLMTitleEngine.generateTitles(backend: backend, compiled: compiled, summaryMarkdown: "",
                                                            ctxSize: contextSize).refinedTitle
    }

    /// The words as the model reads them: a line a passage with its speaker's name, without background voices.
    static func transcript(of note: Note) -> CompiledTranscript {
        let speakers = Dictionary((note.speakers ?? []).map { ($0.byteID, $0) }, uniquingKeysWith: { first, _ in first })
        var lines: [String] = [], names: [String] = []
        for segment in note.transcript {
            let speaker = segment.speakerID.flatMap { speakers[Data($0.utf8)] }
            if speaker?.background == true { continue }
            let words = segment.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !words.isEmpty else { continue }
            lines.append(speaker.map { "\($0.name): \(words)" } ?? words)
            if let name = speaker?.name, names.count < 24, !names.contains(name) { names.append(name) }
        }
        let text = lines.joined(separator: "\n")
        let language = TranscriptLanguage.known(note.language) ?? LocalLLMSummaryPrompt.detectLanguage(from: text) ?? "unknown"
        let tokens = LocalLLMSummaryPrompt.estimateTokens(text)
        return CompiledTranscript(text: text, speakers: names, language: language,
                                  languageName: LocalLLMSummaryPrompt.languageName(for: language) ?? "the same language as the transcript",
                                  estimatedTokens: tokens, compressed: false, originalEstimatedTokens: tokens)
    }
}
