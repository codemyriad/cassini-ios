import Foundation
import ZirmetoNotebook

/// Why local summarization could not run or complete.
public enum SummaryFailure: Hashable, Sendable {
    case insufficientRam
    case insufficientDisk
    case modelNotInstalled
    case runtimeUnavailable
    case pressure
    case emptyTranscript
    case failed
}

/// Live per-note summarization state published to the Meeting screen.
public enum SummaryState: Hashable, Sendable {
    case idle
    case generating
    case generatingTitle
    case failed(SummaryFailure)
}

/// Resolved backend handle ready for one local summarization run.
public struct ResolvedSummaryBackend: Sendable {
    public let backend: any LocalLLMBackend
    /// Provenance model identifier (`<dist id>@<source_sha256>` or backend id).
    public let modelId: String
    public let promptVersion: String

    public init(
        backend: any LocalLLMBackend,
        modelId: String,
        promptVersion: String = NoteSummary.defaultPromptVersion
    ) {
        self.backend = backend
        self.modelId = modelId
        self.promptVersion = promptVersion
    }
}

/// Errors thrown by the backend provider when a local summary backend cannot be opened.
public enum SummaryBackendProviderError: Error, Equatable, Sendable {
    case runtimeUnavailable
    case modelNotInstalled
    case insufficientRam
    case insufficientDisk
}

/// Coordinates on-device `strict-v3-act` summarization and 2-stage progressive title generation off the UI thread.
///
/// Guarantees (D123, `LOCAL-LLM-TIERS.md`):
/// - Serialized with ASR, diarization, semantic search and title refinement via `NativeBudget`.
/// - Preemptible: recording, transcription, speaker analysis, Jetsam memory warnings and serious/critical
///   thermal states immediately cancel active generation and release model weights and KV-cache memory.
/// - Atomic persistence: snapshots `transcriptDigest` before running and rechecks under `NoteStore.mutate`
///   so stale, deleted, or superseded work is never committed; failure or cancellation leaves any prior
///   summary intact.
/// - User-title protection: never overwrites a title with `titleSource == .user`, even on Regenerate.
public actor MeetingSummaryService {
    public typealias BackendLoader = @Sendable (LocalLLMTierSelection) async throws -> ResolvedSummaryBackend

    private let notes: NoteStore
    private let catalog: LocalLLMTierCatalog
    private let hardware: @Sendable () async -> LocalLLMHardwareProfile
    private let loadBackend: BackendLoader
    private let isSuspended: @Sendable () -> Bool
    private let clock: any AppClock
    private let budget: NativeBudget
    private let onStateChange: @Sendable (UUID, SummaryState) -> Void

    private var preemptions = 0
    private var states: [UUID: SummaryState] = [:]
    private var activeNoteID: UUID?
    private var activeTask: Task<Void, Never>?
    private var generation: UInt64 = 0

    public init(
        notes: NoteStore,
        catalog: LocalLLMTierCatalog = .bundled,
        hardware: @escaping @Sendable () async -> LocalLLMHardwareProfile,
        loadBackend: @escaping BackendLoader,
        isSuspended: @escaping @Sendable () -> Bool,
        clock: any AppClock = SystemClock(),
        budget: NativeBudget = .shared,
        onStateChange: @escaping @Sendable (UUID, SummaryState) -> Void = { _, _ in }
    ) {
        self.notes = notes
        self.catalog = catalog
        self.hardware = hardware
        self.loadBackend = loadBackend
        self.isSuspended = isSuspended
        self.clock = clock
        self.budget = budget
        self.onStateChange = onStateChange
    }

    /// Current summarization state for `noteID`.
    public func state(for noteID: UUID) -> SummaryState {
        states[noteID] ?? .idle
    }

    /// Starts (or restarts) local summarization for `noteID`. Cancels any other active summarization.
    public func summarize(noteID: UUID) async {
        if let activeTask {
            activeTask.cancel()
            await activeTask.value
        }
        guard preemptions == 0, !isSuspended() else {
            setState(.failed(.pressure), for: noteID)
            return
        }
        generation &+= 1
        let gen = generation
        activeNoteID = noteID
        setState(.generating, for: noteID)
        activeTask = Task {
            await self.run(noteID: noteID, generation: gen)
            if self.generation == gen {
                self.activeTask = nil
                self.activeNoteID = nil
            }
        }
    }

    /// Cancels active summarization (for `noteID` if specified, or any active note).
    /// Leaves any previous persisted summary intact and resets state to `.idle`.
    public func cancel(noteID: UUID? = nil) async {
        if let noteID, activeNoteID != noteID {
            if case .failed = states[noteID] {
                setState(.idle, for: noteID)
            }
            return
        }
        let target = activeNoteID
        generation &+= 1
        let task = activeTask
        activeTask = nil
        activeNoteID = nil
        task?.cancel()
        await task?.value
        if let target {
            setState(.idle, for: target)
        }
    }

    /// Recording, transcription or speaker analysis is about to start: cancels active summarization
    /// and waits until its backend and `NativeBudget` are released.
    public func beginPreemption() async {
        preemptions += 1
        await cancelActiveForPreemption()
    }

    /// Audio work ended.
    public func endPreemption() {
        preemptions = max(0, preemptions - 1)
    }

    /// Memory warning, thermal state, recording state, or foreground/background state changed.
    public func conditionsChanged() async {
        if isSuspended() {
            await cancelActiveForPreemption()
        }
    }

    /// Waits until no summarization task is currently running (for deterministic tests).
    public func settle() async {
        while let activeTask {
            await activeTask.value
        }
    }

    private func cancelActiveForPreemption() async {
        guard let task = activeTask else { return }
        let target = activeNoteID
        generation &+= 1
        activeTask = nil
        activeNoteID = nil
        task.cancel()
        await task.value
        if let target {
            setState(.idle, for: target)
        }
    }

    private func setState(_ state: SummaryState, for noteID: UUID) {
        guard states[noteID] != state else { return }
        states[noteID] = state
        onStateChange(noteID, state)
    }

    private func run(noteID: UUID, generation gen: UInt64) async {
        guard let snapshot = await notes.note(noteID), snapshot.trashedAt == nil else {
            if self.generation == gen { setState(.idle, for: noteID) }
            return
        }
        let inputText = NoteSummary.modelInputTranscript(for: snapshot)
        guard !inputText.isEmpty else {
            if self.generation == gen { setState(.failed(.emptyTranscript), for: noteID) }
            return
        }
        let expectedDigest = NoteSummary.sha256Hex(inputText)
        let hw = await hardware()
        let selection = LocalLLMTierSelector.select(hardware: hw, catalog: catalog)
        guard let runtimeConfig = selection.runtimeConfig, selection.isLocalLLMEnabled else {
            let failure = Self.classifySelectionFailure(selection, hardware: hw, catalog: catalog)
            if self.generation == gen { setState(.failed(failure), for: noteID) }
            return
        }

        do {
            try Task.checkCancellation()
            guard preemptions == 0, !isSuspended() else {
                if self.generation == gen { setState(.failed(.pressure), for: noteID) }
                return
            }

            try await budget.acquire()
            defer { budget.release() }

            try Task.checkCancellation()
            let resolved = try await loadBackend(selection)
            try Task.checkCancellation()

            let needsTitle = snapshot.titleSource == .meetingWindow
            let runInstantTitle = needsTitle && snapshot.titleGeneration == nil

            if runInstantTitle && self.generation == gen {
                setState(.generatingTitle, for: noteID)
            }

            let pipelineResult = try await LocalLLMPipeline.run(
                backend: resolved.backend,
                transcript: inputText,
                config: runtimeConfig,
                runInstantTitle: runInstantTitle,
                onInstantTitle: { [notes] instant in
                    Task {
                        try? await notes.mutate(noteID) { current in
                            guard current.trashedAt == nil,
                                  NoteSummary.transcriptDigest(for: current) == expectedDigest else { return }
                            current.applyDraftTitle(instant)
                        }
                    }
                }
            )

            try Task.checkCancellation()
            guard self.generation == gen, preemptions == 0, !isSuspended() else {
                if self.generation == gen { setState(.idle, for: noteID) }
                return
            }

            guard pipelineResult.summary.verification.ok else {
                setState(.failed(.failed), for: noteID)
                return
            }

            let summary = NoteSummary(
                markdown: pipelineResult.summary.summaryMarkdown,
                modelId: resolved.modelId,
                promptVersion: resolved.promptVersion,
                generatedAtUtc: NoteSummary.formatUtc(clock.now),
                transcriptDigest: expectedDigest
            )

            try await notes.mutate(noteID) { current in
                guard current.applySummary(summary, expectedDigest: expectedDigest) else { return }
                // D123: NEVER overwrite a user-edited title, even on Regenerate.
                if current.titleSource == .meetingWindow {
                    if let refined = pipelineResult.refinedTitle, !refined.isEmpty {
                        current.applyRefinedTitle(refined)
                    } else if !pipelineResult.instantTitle.isEmpty {
                        current.applyDraftTitle(pipelineResult.instantTitle)
                    }
                }
            }

            if self.generation == gen {
                setState(.idle, for: noteID)
            }
        } catch is CancellationError {
            if self.generation == gen {
                setState(.idle, for: noteID)
            }
        } catch let providerError as SummaryBackendProviderError {
            guard self.generation == gen else { return }
            switch providerError {
            case .runtimeUnavailable: setState(.failed(.runtimeUnavailable), for: noteID)
            case .modelNotInstalled: setState(.failed(.modelNotInstalled), for: noteID)
            case .insufficientRam: setState(.failed(.insufficientRam), for: noteID)
            case .insufficientDisk: setState(.failed(.insufficientDisk), for: noteID)
            }
        } catch {
            if self.generation == gen {
                setState(.failed(.failed), for: noteID)
            }
        }
    }

    private static func classifySelectionFailure(
        _ selection: LocalLLMTierSelection,
        hardware: LocalLLMHardwareProfile,
        catalog: LocalLLMTierCatalog
    ) -> SummaryFailure {
        if let lowest = catalog.tiers.min(by: { $0.rank < $1.rank }),
           hardware.freeDiskGiB < lowest.minDiskGiB {
            return .insufficientDisk
        }
        return .insufficientRam
    }
}
