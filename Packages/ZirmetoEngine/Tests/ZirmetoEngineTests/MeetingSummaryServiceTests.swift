import Foundation
import Synchronization
import Testing
@testable import ZirmetoEngine
import ZirmetoEngineTesting
import ZirmetoNotebook

struct MeetingSummaryServiceTests {
    private static let validSummaryMarkdown = """
    # Meeting Summary

    ## Overview
    The team reviewed the Q4 release checklist and confirmed Friday as the launch date.

    ## Key Points
    - QA sign-off is complete for iOS and iPadOS.
    - Release notes are ready for TestFlight.

    ## Decisions
    - Ship the Q4 release on Friday morning.

    ## Action Items
    - Alice: publish the TestFlight build on Friday.

    ## Open Questions
    None.

    ## Next Step
    Monitor crash telemetry after the Friday TestFlight rollout.
    """

    private static let refinedTitleJSON = """
    {"titles":["Q4 Release Checklist","Friday TestFlight Launch","Release Sign-Off Review"]}
    """

    private final class ScriptedBackend: LocalLLMBackend, @unchecked Sendable {
        let modelName: String
        private let responses: Mutex<[String]>
        private let onComplete: (@Sendable () async throws -> Void)?

        init(
            modelName: String = "gemma-4-e2b-it-iq4_xs@test",
            responses: [String],
            onComplete: (@Sendable () async throws -> Void)? = nil
        ) {
            self.modelName = modelName
            self.responses = Mutex(responses)
            self.onComplete = onComplete
        }

        func complete(_ request: LocalLLMCompletionRequest) async throws -> LocalLLMCompletionResponse {
            try Task.checkCancellation()
            if let onComplete {
                try await onComplete()
            }
            try Task.checkCancellation()
            let next: String = responses.withLock { list in
                guard !list.isEmpty else { return "" }
                return list.removeFirst()
            }
            return LocalLLMCompletionResponse(content: next, finishReason: "stop", model: modelName)
        }
    }

    private func makeStore() throws -> (NoteStore, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("summary-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (try NoteStore(root: dir), dir)
    }

    private func sampleNote(title: String = "Dec 17, 10:00", source: NoteTitleSource = .meetingWindow) -> Note {
        var note = Note(title: title)
        note.titleSource = source
        note.status = .ready
        note.speakers = [NoteSpeaker(id: "s1", name: "Alice")]
        note.transcript = [
            TranscriptSegment(text: "Let us review the Q4 release checklist and ship on Friday.", start: 0, end: 4, speakerID: "s1")
        ]
        return note
    }

    private let capableIPhone = LocalLLMHardwareProfile(
        platform: .iPhone,
        totalRamGiB: 8.0,
        freeRamGiB: 4.5,
        freeDiskGiB: 20.0,
        jetsamHeadroomGiB: 4.0
    )

    @Test func summarizesPersistsAndUpdatesMeetingWindowTitle() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let note = sampleNote(title: "Dec 17, 10:00", source: .meetingWindow)
        try await store.create(note)

        let backend = ScriptedBackend(responses: [
            "Q4 Release Checklist",
            Self.validSummaryMarkdown,
            Self.refinedTitleJSON,
        ])
        let clock = FakeClock(now: Date(timeIntervalSince1970: 1_765_900_000))
        let service = MeetingSummaryService(
            notes: store,
            hardware: { self.capableIPhone },
            loadBackend: { _ in ResolvedSummaryBackend(backend: backend, modelId: "gemma-4-e2b-it-iq4_xs@sha") },
            isSuspended: { false },
            clock: clock
        )

        await service.summarize(noteID: note.id)
        await service.settle()

        let saved = try #require(await store.note(note.id))
        let summary = try #require(saved.currentSummary)
        #expect(summary.markdown.contains("# Meeting Summary"))
        #expect(summary.modelId == "gemma-4-e2b-it-iq4_xs@sha")
        #expect(summary.promptVersion == NoteSummary.defaultPromptVersion)
        #expect(summary.transcriptDigest == NoteSummary.transcriptDigest(for: saved))
        #expect(saved.titleSource == .meetingWindow)
        #expect(saved.titleGeneration == .refined)
        #expect(saved.title != "Dec 17, 10:00")
        #expect(await service.state(for: note.id) == .idle)
    }

    @Test func neverOverwritesUserEditedTitleEvenOnRegenerate() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let note = sampleNote(title: "My Custom Board Meeting", source: .user)
        try await store.create(note)

        let backend = ScriptedBackend(responses: [
            Self.validSummaryMarkdown,
            Self.refinedTitleJSON,
        ])
        let service = MeetingSummaryService(
            notes: store,
            hardware: { self.capableIPhone },
            loadBackend: { _ in ResolvedSummaryBackend(backend: backend, modelId: "gemma-4-e2b-it-iq4_xs@sha") },
            isSuspended: { false }
        )

        await service.summarize(noteID: note.id)
        await service.settle()

        let saved = try #require(await store.note(note.id))
        #expect(saved.currentSummary != nil)
        #expect(saved.title == "My Custom Board Meeting")
        #expect(saved.titleSource == .user)
        #expect(saved.titleGeneration == nil)
    }

    @Test func jetsamMemoryWarningCancelsActiveGenerationAndPreservesPreviousSummary() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        var note = sampleNote(title: "Standup", source: .user)
        let priorDigest = NoteSummary.transcriptDigest(for: note)
        let prior = NoteSummary(
            markdown: "# Meeting Summary\n\n## Overview\nPrior summary.",
            modelId: "prior@sha",
            generatedAtUtc: "2026-12-17T20:00:00Z",
            transcriptDigest: priorDigest
        )
        note.applySummary(prior, expectedDigest: priorDigest)
        try await store.create(note)

        let suspended = Mutex(false)
        let started = AsyncStream<Void>.makeStream()
        let backend = ScriptedBackend(responses: [Self.validSummaryMarkdown]) {
            started.continuation.yield()
            // Wait until cancelled by memory warning.
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(5))
            }
            throw CancellationError()
        }

        let service = MeetingSummaryService(
            notes: store,
            hardware: { self.capableIPhone },
            loadBackend: { _ in ResolvedSummaryBackend(backend: backend, modelId: "new@sha") },
            isSuspended: { suspended.withLock { $0 } }
        )

        await service.summarize(noteID: note.id)
        for await _ in started.stream { break }

        suspended.withLock { $0 = true }
        await service.conditionsChanged()
        await service.settle()

        let saved = try #require(await store.note(note.id))
        #expect(saved.currentSummary == prior)
        #expect(await service.state(for: note.id) == .idle)
    }

    @Test func foregroundRecordingPreemptionCancelsImmediately() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let note = sampleNote()
        try await store.create(note)

        let started = AsyncStream<Void>.makeStream()
        let backend = ScriptedBackend(responses: [Self.validSummaryMarkdown]) {
            started.continuation.yield()
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(5))
            }
            throw CancellationError()
        }

        let service = MeetingSummaryService(
            notes: store,
            hardware: { self.capableIPhone },
            loadBackend: { _ in ResolvedSummaryBackend(backend: backend, modelId: "test@sha") },
            isSuspended: { false }
        )

        await service.summarize(noteID: note.id)
        for await _ in started.stream { break }

        await service.beginPreemption()
        await service.settle()
        #expect(await service.state(for: note.id) == .idle)
        #expect((await store.note(note.id))?.summary == nil)
        await service.endPreemption()
    }

    @Test func reportsInsufficientRamAndInsufficientDiskClearly() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let note = sampleNote()
        try await store.create(note)

        let lowRam = LocalLLMHardwareProfile(platform: .iPhone, totalRamGiB: 4.0, freeRamGiB: 1.5, freeDiskGiB: 20.0, jetsamHeadroomGiB: 1.5)
        let ramService = MeetingSummaryService(
            notes: store,
            hardware: { lowRam },
            loadBackend: { _ in throw SummaryBackendProviderError.runtimeUnavailable },
            isSuspended: { false }
        )
        await ramService.summarize(noteID: note.id)
        await ramService.settle()
        #expect(await ramService.state(for: note.id) == .failed(.insufficientRam))

        let lowDisk = LocalLLMHardwareProfile(platform: .iPhone, totalRamGiB: 8.0, freeRamGiB: 4.5, freeDiskGiB: 1.0, jetsamHeadroomGiB: 4.0)
        let diskService = MeetingSummaryService(
            notes: store,
            hardware: { lowDisk },
            loadBackend: { _ in throw SummaryBackendProviderError.runtimeUnavailable },
            isSuspended: { false }
        )
        await diskService.summarize(noteID: note.id)
        await diskService.settle()
        #expect(await diskService.state(for: note.id) == .failed(.insufficientDisk))
    }

    @Test func installedPinnedSummaryModelResolvesThroughModelDescriptorPathAndSummarizes() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let modelRoot = dir.appendingPathComponent("models-root", isDirectory: true)
        try FileManager.default.createDirectory(at: modelRoot, withIntermediateDirectories: true)

        let note = sampleNote()
        try await store.create(note)

        let payload = "pinned-gemma-4-e2b-it-iq4_xs-weights"
        let payloadData = Data(payload.utf8)
        let sha = NoteSummary.sha256Hex(payload)
        let filename = "gemma-4-e2b-it-iq4_xs.gguf"
        let artifact = Artifact(filename, Int64(payloadData.count), sha)
        let pinnedSummary = ModelDescriptor("gemma-4-e2b-it-iq4_xs", sha, [artifact])
        let verifier = ModelVerifier()

        // 1. A stray unverified <root>/<modelId>.gguf file is ignored and pruned.
        let stray = modelRoot.appendingPathComponent(filename)
        try payloadData.write(to: stray)

        let loader = SummaryModelResolver.makeBackendLoader(
            root: modelRoot,
            summaryModels: [pinnedSummary],
            verifier: verifier,
            isRuntimeAvailable: { true },
            makeBackend: { resolved in
                #expect(resolved.modelPath == pinnedSummary.path(in: modelRoot, filename))
                #expect(resolved.modelPin == pinnedSummary.pin)
                return ScriptedBackend(responses: [
                    "Q4 Release Checklist",
                    Self.validSummaryMarkdown,
                    Self.refinedTitleJSON,
                ])
            }
        )

        let service = MeetingSummaryService(
            notes: store,
            hardware: { self.capableIPhone },
            loadBackend: loader,
            isSuspended: { false }
        )

        // Before pinned install, summary fails with .modelNotInstalled (stray root GGUF is not trusted).
        await service.summarize(noteID: note.id)
        await service.settle()
        #expect(await service.state(for: note.id) == .failed(.modelNotInstalled))

        // 2. Install through LocalLLMModelInstall -> ModelRepository.installModel into <root>/models/<id>/<sha>/.
        let repo = ModelRepository(
            root: modelRoot,
            consent: InMemoryConsent(),
            fetcher: StubSummaryFetcher(payload: payloadData),
            verifier: verifier
        )
        let installer = LocalLLMModelInstall(
            model: pinnedSummary,
            root: modelRoot,
            storage: FakeStorage(availableBytes: 10_000_000_000),
            online: { true },
            installAction: { descriptor, progress in
                try await repo.installModel(descriptor, progress: progress)
            }
        )
        await installer.start().value
        #expect(installer.state == .idle)
        #expect(pinnedSummary.ready(in: modelRoot))

        // Prune removes the stray root file while retaining the pinned summary model.
        ModelRepository.prune(root: modelRoot, retaining: ModelCatalog.retained + [pinnedSummary])
        #expect(!FileManager.default.fileExists(atPath: stray.path))
        #expect(pinnedSummary.ready(in: modelRoot))

        // Reset session cache so SummaryModelResolver must verify SHA-256 on disk before loading.
        verifier.reset()

        // 3. Production resolver loads via ModelDescriptor.path, verifies SHA-256, and persists <id>@<sha>.
        await service.summarize(noteID: note.id)
        await service.settle()
        #expect(await service.state(for: note.id) == .idle)

        let saved = try #require(await store.note(note.id))
        let summary = try #require(saved.summary)
        #expect(summary.modelId == pinnedSummary.pin)
        #expect(summary.markdown.contains("# Meeting Summary"))

        // 4. Corrupting the installed artifact fails verification and rejects summarization.
        verifier.reset()
        let installedFile = URL(fileURLWithPath: pinnedSummary.path(in: modelRoot, filename))
        var corrupted = payloadData
        corrupted[0] ^= 0xFF
        try corrupted.write(to: installedFile)

        await service.summarize(noteID: note.id)
        await service.settle()
        #expect(await service.state(for: note.id) == .failed(.modelNotInstalled))
    }
}

private struct InMemoryConsent: ModelConsentRecords {
    func consentAt() async -> Date? { nil }
    func recordConsent() async {}
    func recordDeclined() async {}
}

private struct StubSummaryFetcher: ModelFetching {
    let payload: Data

    func fetch(_ model: ModelDescriptor, into directory: URL,
               progress: @escaping @Sendable (Int64, Bool) -> Void) async throws {
        try Data("NOTICE".utf8).write(to: directory.appendingPathComponent(ModelDescriptor.noticeFile))
        for artifact in model.artifacts {
            try payload.write(to: directory.appendingPathComponent(artifact.name))
            progress(Int64(payload.count), true)
        }
    }
}
