import ZirmetoNotebook
import Foundation

/// Stage 2 of automatic titles (D-1488, D123): while nothing else needs the device, refines the titles Zirmeto gave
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
    /// The note snapshot this launch has tried, so a title the model could not improve is not tried over and over.
    private var attempted: [UUID: Evidence] = [:]

    private struct Evidence: Equatable, Sendable {
        let transcript: [TranscriptSegment]
        let speakers: [NoteSpeaker]?
        let language: String
        let title: String
        let titleGeneration: NoteTitleGeneration?
        let summary: NoteSummary?

        init(_ note: Note) {
            transcript = note.transcript
            speakers = note.speakers
            language = note.language
            title = note.title
            titleGeneration = note.titleGeneration
            summary = note.summary
        }
    }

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
        guard TitleRefinementPolicy.choose(await models()) != nil, await next() != nil else { return }
        do {
            try await budget.acquire()
            defer { budget.release() }
            try Task.checkCancellation()
            guard mayRun,
                  let firstNote = await next(),
                  let model = TitleRefinementPolicy.choose(await models()) else { return }
            try Task.checkCancellation()
            guard mayRun else { return }
            let backend = try await model.load()
            var pendingNote = firstNote
            while true {
                let note = pendingNote
                try Task.checkCancellation()
                guard mayRun else { return }
                let title: String?
                do {
                    title = try await Self.refinedTitle(for: note, backend: backend, contextSize: model.contextSize)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    title = nil
                }
                // A stopped generation is not an answer: the note is tried again.
                try Task.checkCancellation()
                guard mayRun else { return }
                attempted[note.id] = Evidence(note)
                if let title {
                    let expectedDigest = NoteSummary.transcriptDigest(for: note)
                    try await notes.mutate(note.id) { [note, expectedDigest] current in
                        // Only over the exact title and evidence it was made from: user renames, clears,
                        // transcript/speaker/summary edits, trash, active recording, cancellation, or a concurrent Apple result win.
                        guard !Task.isCancelled,
                              current.trashedAt == nil,
                              !current.isRecording,
                              current.titleSource == .meetingWindow,
                              current.title == note.title,
                              current.titleGeneration == note.titleGeneration,
                              current.language == note.language,
                              current.transcript == note.transcript,
                              current.speakers == note.speakers,
                              NoteSummary.transcriptDigest(for: current) == expectedDigest,
                              current.currentSummary == note.currentSummary else { return }
                        current.applyRefinedTitle(title)
                    }
                }
                guard mayRun, let nextNote = await next() else { break }
                pendingNote = nextNote
            }
        } catch {
            // Cancelled, not loadable or not saved: the draft stays, and the next change of conditions tries again.
        }
    }

    /// The newest note whose title is still Zirmeto's own, not refined, and has a valid Stage 2 input.
    private func next() async -> Note? {
        await notes.all().first { note in
            guard note.titleSource == .meetingWindow,
                  note.titleGeneration != .refined,
                  note.trashedAt == nil,
                  !note.isRecording,
                  !note.transcript.isEmpty,
                  attempted[note.id] != Evidence(note) else { return false }
            if Self.verifiedSummary(for: note) != nil {
                return !Self.transcript(of: note).text.isEmpty
            }
            return Self.standaloneInput(for: note) != nil
        }
    }

    /// Returns the note's persisted summary only when it is schema-valid, matches the current transcript digest,
    /// and passes `LocalLLMSummaryVerifier.verify`. Otherwise `nil`, so Stage 2 uses the standalone branch.
    static func verifiedSummary(for note: Note) -> NoteSummary? {
        guard let summary = note.currentSummary,
              LocalLLMSummaryVerifier.verify(summary.markdown).ok else { return nil }
        return summary
    }

    /// Builds the vetted `title-v2-standalone` input for `note` using Stage 1 `RecurringTopicTitle`
    /// as the single source of truth. Returns `nil` for date/room-only drafts, unsupported languages,
    /// missing/mismatched Stage 1 drafts, or transcripts with no qualifying recurring topic.
    static func standaloneInput(for note: Note) -> StandaloneTitleInput? {
        guard note.titleSource == .meetingWindow, note.titleGeneration == .instant else { return nil }
        let background = Set((note.speakers ?? []).filter(\.background).map(\.byteID))
        let passages = note.transcript.lazy
            .filter { segment in segment.speakerID.map { !background.contains(Data($0.utf8)) } ?? true }
            .map(\.text)
        let supported = RecurringTopicTitle.supports(language: note.language)
            || (RecurringTopicTitle.isUndetermined(language: note.language)
                && RecurringTopicTitle.hasKnownFiller(passages: passages))
        guard supported, let analysis = RecurringTopicTitle.analyze(passages: passages) else { return nil }
        guard note.title.precomposedStringWithCanonicalMapping == analysis.draft else { return nil }
        let language = TranscriptLanguage.known(note.language) ?? "und"
        return StandaloneTitleInput(draft: analysis.draft, language: language, evidence: analysis.evidence)
    }

    static func refinedTitle(for note: Note, backend: any LocalLLMBackend, contextSize: Int) async throws -> String? {
        if let summary = verifiedSummary(for: note) {
            let compiled = transcript(of: note)
            guard !compiled.text.isEmpty else { return nil }
            return try await LocalLLMTitleEngine.generateTitles(
                backend: backend,
                compiled: compiled,
                summaryMarkdown: summary.markdown,
                ctxSize: contextSize
            ).refinedTitle
        }
        guard let input = standaloneInput(for: note) else { return nil }
        let speakers = (note.speakers ?? []).filter { !$0.background }.map(\.name)
        return try await LocalLLMTitleEngine.generateStandaloneTitle(
            backend: backend,
            input: input,
            speakers: speakers,
            ctxSize: contextSize
        )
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
