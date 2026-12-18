import Foundation
import Testing
@testable import ZirmetoEngine
import ZirmetoEngineTesting
import ZirmetoNotebook

@MainActor @Suite(.serialized) struct RecognizerRetryTests {
    @Test func aFailedResetOfARunningJobKeepsItsProgressAndItsFrozenStyle() async throws {
        let h = try QueueHarness(recognizer: SpeechRecognizer.cohereNano.rawValue,
                                 work: { _ in UndeletableDraft() })
        defer { h.tearDown() }
        try await h.start()
        h.settings.chooseTranscriptStyle(.verbatim)
        let id = try await h.note("Document")
        #expect(await h.coordinator.transcribe(id) == .queued(changed: true))
        let first = try await h.run(0)
        h.settings.chooseTranscriptStyle(.clean)
        #expect(await h.coordinator.startOver(id) == .refused(.queueUnavailable))
        #expect(first.stopRequest == .cancel)
        await h.coordinator.awaitIdle()
        let prior = try #require(await h.job(id))
        #expect(prior.state == .paused && prior.pauseReason == .user)
        #expect(prior.doneMs == 200 && prior.effectiveTranscriptStyle == .verbatim)
        #expect(try JobRepository(root: h.root).load() == [prior])
        #expect(h.runner.runs.count == 1)
    }

    @Test func startOverKeepsTheKindButUsesFreshConsentAndStyle() async throws {
        let cohere = SpeechRecognizer.cohereNano.rawValue
        let h = try QueueHarness(recognizer: cohere)
        defer { h.tearDown() }
        try await h.start(visible: false)
        h.settings.queueHold = .system
        h.settings.chooseTranscriptStyle(.clean)
        h.settings.speechLanguage = "it-IT"
        h.consented = false
        for kind in [JobKind.transcribe, .transcribeAgain, .speakersOnly] {
            let id = try await h.note("Document")
            try await h.jobs.enqueue(id, kind: kind, language: "en-US", now: h.clock.now,
                                     recognizer: "whistle", transcriptStyle: .verbatim)
            try await h.jobs.transition(id, now: h.clock.now) { $0.state = .failed; $0.failure = .checkpointMismatch }
            h.checkpoints.save(id, .saved(doneMs: 200, totalMs: 1000, words: 1), language: "en-US", recognizer: "whistle")
            #expect(await h.coordinator.startOver(id) == .needsConsent)
            let reset = try #require(await h.job(id))
            #expect(reset.state == .needsConsent && reset.kind == kind)
            #expect(reset.recognizer == cohere && reset.effectiveTranscriptStyle == .clean)
            #expect(reset.language == (kind == .speakersOnly ? "" : "it-IT"))
            #expect(reset.doneMs == 0 && reset.failure == nil && reset.needsWorkReset == nil)
            #expect(!h.checkpoints.hasWork(id))
        }
    }

    @Test func startOverCannotQueueAnUndeletableCheckpoint() async throws {
        let h = try QueueHarness(recognizer: SpeechRecognizer.cohereNano.rawValue,
                                 work: { _ in UndeletableDraft() })
        defer { h.tearDown() }
        try await h.start(visible: false)
        h.settings.queueHold = .system
        h.settings.chooseTranscriptStyle(.clean)
        let id = try await h.note("Document")
        try await h.jobs.enqueue(id, kind: .transcribeAgain, language: "en-US", now: h.clock.now,
                                 recognizer: "whistle", transcriptStyle: .verbatim)
        try await h.jobs.transition(id, now: h.clock.now) { $0.state = .paused; $0.pauseReason = .user }
        let prior = try #require(await h.job(id))
        #expect(await h.coordinator.startOver(id) == .refused(.queueUnavailable))
        #expect(await h.job(id) == prior)
        #expect(try JobRepository(root: h.root).load() == [prior])
        #expect(try await h.jobs.claimNext(now: h.clock.now) == nil)
    }

    @Test func aNewVersionCannotResumeACompletedCheckpointLeftAfterTheJobWasRemoved() async throws {
        let cohere = SpeechRecognizer.cohereNano
        let h = try QueueHarness(recognizer: cohere.rawValue, work: { NoteWorkFolders(notes: $0) })
        defer { h.tearDown() }
        try await h.start(visible: false)
        h.settings.queueHold = .system
        h.settings.chooseTranscriptStyle(.clean)
        let files = CheckpointFiles(notes: h.notes)
        for allowed in [true, false] {
            h.consented = allowed
            let id = try await h.note("Document")
            let audio = h.notes.directory(for: id).appendingPathComponent("audio.m4a")
            try Data([1, 2]).write(to: audio)
            let words = [TranscriptSegment(text: "Previous words", start: 0, end: 1)]
            let version = UUID()
            try await h.notes.mutate(id) {
                $0.transcript = words
                $0.saveCurrentVersion(.transcription, id: version)
                $0.status = .ready
            }
            let model = cohere.checkpointModel(language: h.settings.speechLanguage)
            var old = CheckpointState(source: "audio.m4a", signature: CheckpointState.signature(of: audio),
                                      model: model, segments: words, doneMs: 4000, totalMs: 4000, elapsedMs: 100,
                                      wordsComplete: true, transcriptStyle: .clean)
            old.transcriptVersionID = version
            try files.save(old, for: id)
            let saved = try #require(try files.load(id))
            try saved.validate(.init(source: old.source, signature: old.signature, model: model, transcriptStyle: .clean))
            #expect(await h.job(id) == nil)
            let outcome = await h.coordinator.transcribe(id, intent: .newVersion)
            #expect(outcome == (allowed ? .queued(changed: true) : .needsConsent))
            #expect(!files.exists(id))
            #expect(await h.notes.note(id)?.selectedVersionID == version)
            let request = try #require(await h.job(id))
            #expect(request.state == (allowed ? .queued : .needsConsent))
            #expect(request.needsWorkReset == nil && request.doneMs == 0)
        }
    }

    @Test func aNewVersionDoesNotClaimTheRecordersPrecomputedWorkDuringStop() async throws {
        let h = try QueueHarness(recognizer: SpeechRecognizer.cohereNano.rawValue)
        defer { h.tearDown() }
        try await h.start(visible: false)
        h.settings.queueHold = .system
        h.settings.chooseTranscriptStyle(.clean)
        let id = try await h.note("Recording")
        let progress = CheckpointStatus.saved(doneMs: 200, totalMs: 1000, words: 1)
        h.checkpoints.save(id, progress)
        try await h.notes.mutate(id) { $0.audio = .live; $0.status = .recording }
        #expect(await h.coordinator.transcribe(id, intent: .newVersion) == .refused(.recording))
        h.coordinator.beginFinalizing(id)
        try await h.notes.mutate(id) {
            $0.audio = .plain
            $0.status = .queued
            $0.captureTranscriptStyle = .verbatim
        }
        #expect(await h.coordinator.transcribe(id, intent: .newVersion) == .refused(.recording))
        h.coordinator.endFinalizing(id)
        // Audio is ready, but the automatic request may still be awaiting consent checks.
        #expect(await h.coordinator.transcribe(id, intent: .newVersion) == .queued(changed: false))
        #expect(await h.job(id) == nil)
        #expect(await h.coordinator.handOff(id) == .queued)
        #expect(await h.job(id)?.effectiveTranscriptStyle == .verbatim)
        #expect(await h.checkpoints.status(of: id) == progress)
        #expect(!h.checkpoints.discarded.contains(id))
    }

    @Test func anUndeletableOrphanCannotBecomeRunnable() async throws {
        let h = try QueueHarness(recognizer: SpeechRecognizer.cohereNano.rawValue,
                                 work: { _ in UndeletableDraft() })
        defer { h.tearDown() }
        try await h.start(visible: false)
        h.settings.queueHold = .system
        let id = try await h.note("Document")
        #expect(await h.coordinator.transcribe(id, intent: .newVersion) == .refused(.queueUnavailable))
        #expect(await h.job(id) == nil)
        #expect(try JobRepository(root: h.root).load().isEmpty)
    }

    @Test func aFailedQueueWriteDoesNotDeleteThePreviousDraftOrItsStyle() async throws {
        let h = try QueueHarness(recognizer: SpeechRecognizer.cohereNano.rawValue)
        defer { h.tearDown() }
        try await h.start(visible: false)
        let id = try await h.note("Document")
        try await h.jobs.enqueue(id, kind: .transcribeAgain, language: "en-US", now: h.clock.now,
                                 recognizer: "whistle", transcriptStyle: .verbatim)
        try await h.jobs.transition(id, now: h.clock.now) { $0.state = .failed; $0.failure = .model }
        let previous = try #require(await h.job(id))
        let progress = CheckpointStatus.saved(doneMs: 200, totalMs: 1000, words: 1)
        h.checkpoints.save(id, progress, language: "en-US", recognizer: "whistle")
        h.checkpoints.addNames(id)
        let orphan = try await h.note("Orphan")
        h.checkpoints.save(orphan, progress, language: "en-US", recognizer: "whistle")
        let files = FileManager.default
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: h.root.path)
        defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: h.root.path) }
        #expect(await h.coordinator.transcribe(id, intent: .newVersion) == .refused(.queueUnavailable))
        #expect(await h.job(id) == previous)
        #expect(try JobRepository(root: h.root).load() == [previous])
        #expect(await h.checkpoints.status(of: id) == progress)
        #expect(!h.checkpoints.discarded.contains(id))
        #expect(await h.coordinator.transcribe(orphan, intent: .newVersion) == .refused(.queueUnavailable))
        #expect(await h.job(orphan) == nil)
        #expect(await h.checkpoints.status(of: orphan) == progress)
        #expect(!h.checkpoints.discarded.contains(orphan))
    }

    @Test func interruptedReplacementNeverRunsAnOldDraftEvenIfTheModelAndLanguageMatch() async throws {
        let cohere = SpeechRecognizer.cohereNano.rawValue
        for waiting in [false, true] {
            let h = try QueueHarness(recognizer: cohere)
            defer { h.tearDown() }
            try await h.start(visible: false)
            let id = try await h.note("Document")
            var staged = Job(noteID: id, seq: 1, kind: .transcribeAgain, state: .failed, failure: .save,
                             language: "en-US", enqueuedAt: h.clock.now, recognizer: cohere, transcriptStyle: .clean)
            staged.needsWorkReset = true
            try await h.jobs.replace([], adding: [staged])
            if waiting {
                h.checkpoints.save(id, .saved(doneMs: 200, totalMs: 1000, words: 1), language: "en-US", recognizer: cohere)
                h.checkpoints.addNames(id)
            } // The other crash point is after removal and before the queue write.
            let reopened = try h.reopened()
            try await reopened.start(visible: false)
            reopened.settings.speechLanguage = "it-IT"
            reopened.settings.chooseTranscriptStyle(.verbatim)
            reopened.consented = !waiting
            #expect(try await reopened.jobs.claimNext(now: h.clock.now) == nil)
            let outcome = await reopened.coordinator.transcribe(id, kind: .transcribeAgain)
            #expect(outcome == (waiting ? .needsConsent : .queued(changed: true)))
            let request = try #require(await reopened.job(id))
            #expect(request.needsWorkReset == nil)
            #expect(request.language == "en-US" && request.recognizer == cohere)
            #expect(request.effectiveTranscriptStyle == .clean && request.doneMs == 0)
            #expect(!(await reopened.checkpoints.holdsDraft(id)))
            #expect(try JobRepository(root: h.root).load() == [request])
        }
    }

    @Test func anUndeletableDraftLeavesThePriorRequestUnchanged() async throws {
        let h = try QueueHarness(recognizer: SpeechRecognizer.cohereNano.rawValue,
                                 work: { _ in UndeletableDraft() })
        defer { h.tearDown() }
        try await h.start(visible: false)
        let id = try await h.note("Document")
        let previous = try await h.jobs.enqueue(id, kind: .transcribeAgain, language: "en-US", now: h.clock.now,
                                                waitingForConsent: true, recognizer: "whistle", transcriptStyle: .verbatim)
        #expect(await h.coordinator.transcribe(id, intent: .newVersion) == .refused(.queueUnavailable))
        #expect(await h.job(id) == previous)
        #expect(try JobRepository(root: h.root).load() == [previous])
        #expect(try await h.jobs.claimNext(now: h.clock.now) == nil)
    }

    private struct UndeletableDraft: JobCheckpoints {
        func status(of noteID: UUID) async -> CheckpointStatus { .saved(doneMs: 200, totalMs: 1000, words: 1) }
        func discard(_ noteID: UUID) async throws { throw CocoaError(.fileWriteNoPermission) }
        func notesWithWork() async -> Set<UUID> { [] }
    }

    @Test func explicitVersionReplacesAnOlderRequestButConsentAndRetryContinueTheSameRequest() async throws {
        let cohere = SpeechRecognizer.cohereNano.rawValue
        for prior in [JobKind.speakersOnly, .transcribeAgain] {
            for state in [JobState.needsConsent, .failed] {
                let h = try QueueHarness(recognizer: cohere)
                defer { h.tearDown() }
                try await h.start(visible: false)
                h.settings.speechLanguage = "it-IT"
                h.settings.chooseTranscriptStyle(.clean)
                let id = try await h.note("Document")
                let old = prior == .speakersOnly ? "whistle" : cohere
                try await h.jobs.enqueue(id, kind: prior, language: "en-US", now: h.clock.now,
                                         recognizer: old, transcriptStyle: .verbatim)
                try await h.jobs.transition(id, now: h.clock.now) {
                    $0.state = state
                    $0.doneMs = 800; $0.totalMs = 1000; $0.words = 3
                }
                h.checkpoints.save(id, .saved(doneMs: 800, totalMs: 1000, words: 3), language: "en-US", recognizer: old)
                h.consented = false
                #expect(await h.coordinator.transcribe(id, intent: .newVersion) == .needsConsent)
                let pending = try #require(await h.job(id))
                #expect(pending.kind == .transcribeAgain && pending.state == .needsConsent)
                #expect(pending.recognizer == cohere && pending.effectiveTranscriptStyle == .clean)
                #expect(pending.language == "it-IT" && pending.doneMs == 0 && pending.totalMs == nil && pending.words == 0)
                #expect(await h.checkpoints.status(of: id) == .missing)
                #expect(await h.coordinator.modelDownloadContext(for: id).recognizer == cohere)

                h.settings.chooseTranscriptStyle(.verbatim)
                h.consented = true
                #expect(await h.coordinator.transcribe(id, kind: pending.kind) == .queued(changed: true))
                #expect(await h.job(id)?.effectiveTranscriptStyle == .clean, "Granting consent is not a new job")
                try await h.jobs.transition(id, now: h.clock.now) { $0.state = .failed; $0.failure = .modelDownload }
                #expect(await h.coordinator.transcribe(id, kind: pending.kind) == .queued(changed: true))
                #expect(await h.job(id)?.effectiveTranscriptStyle == .clean, "Retry without changing engines keeps the job")
            }
        }
    }

    @Test func explicitVersionChecksConsentForTheRequestedRecognizer() async throws {
        let cohere = SpeechRecognizer.cohereNano.rawValue
        let h = try QueueHarness(recognizer: cohere, consentForRecognizer: { value in
            ModelConsent(unavailability: { _, _ in value == cohere ? nil : .model }) { _, _ in true }
        })
        defer { h.tearDown() }
        try await h.start(visible: false)
        let id = try await h.note("Document")
        try await h.jobs.enqueue(id, kind: .speakersOnly, language: "", now: h.clock.now, waitingForConsent: true,
                                 recognizer: "whistle", transcriptStyle: .verbatim)
        #expect(await h.coordinator.transcribe(id, intent: .newVersion) == .queued(changed: true))
        let queued = try #require(await h.job(id))
        #expect(queued.recognizer == cohere && queued.effectiveTranscriptStyle == .clean)
        #expect(queued.kind == .transcribeAgain && queued.state == .queued)
    }

    @Test func aFreshRetrySwitchingToCohereUsesTheNewStyleButAResumeKeepsItsOwn() async throws {
        let cohere = SpeechRecognizer.cohereNano.rawValue
        let h = try QueueHarness(recognizer: cohere)
        defer { h.tearDown() }
        try await h.start(visible: false)
        h.settings.chooseTranscriptStyle(.clean)
        for resumed in [true, false] {
            let id = try await h.note("Recording")
            try await h.jobs.enqueue(id, kind: .transcribe, language: "en-US", now: h.clock.now,
                                      recognizer: resumed ? cohere : "whistle", transcriptStyle: .verbatim)
            try await h.jobs.transition(id, now: h.clock.now) {
                $0.state = .failed
                $0.failure = .model
            }
            if resumed { h.checkpoints.save(id, .saved(doneMs: 200, totalMs: 1000, words: 1)) }
            #expect(await h.coordinator.transcribe(id) == .queued(changed: true))
            let job = try #require(await h.job(id))
            #expect(job.recognizer == cohere)
            #expect(job.effectiveTranscriptStyle == (resumed ? .verbatim : .clean))
        }
    }

    @Test func freshFailedRetryUsesSelectedModelAndItsConsent() async throws {
        for previous in [nil, "appleSpeech"] as [String?] {
            let h = try QueueHarness(recognizer: "whistle", consentForRecognizer: { recognizer in
                ModelConsent(unavailability: { _, _ in recognizer == "whistle" ? nil : .model }) { _, _ in true }
            })
            defer { h.tearDown() }
            try await h.start(visible: false)
            let id = try await h.note("English recording")
            try await h.jobs.enqueue(id, kind: .transcribe, language: "en-US", now: h.clock.now, recognizer: previous)
            try await h.jobs.transition(id, now: h.clock.now) {
                $0.state = .failed; $0.failure = .model; $0.doneMs = 100; $0.words = 1
            }
            let existing = await h.job(id)
            #expect(await h.coordinator.adoptsSelectedRecognizer(existing))
            #expect(await h.coordinator.transcribe(id) == .queued(changed: true))
            let job = try #require(await h.job(id))
            #expect(job.recognizer == "whistle")
            #expect(job.doneMs == 0 && job.words == 0 && job.totalMs == nil)
        }
    }

    @Test func savedPausedAndUnknownJobsKeepTheirBackend() async throws {
        let h = try QueueHarness(recognizer: "whistle")
        defer { h.tearDown() }
        try await h.start(visible: false)
        for scenario in ["saved", "paused", "unknown", "corrupt", "speakers"] {
            let id = try await h.note("English recording")
            let backend = scenario == "unknown" ? "future-engine" : "appleSpeech"
            let kind: JobKind = scenario == "speakers" ? .speakersOnly : .transcribe
            try await h.jobs.enqueue(id, kind: kind, language: "en-US", now: h.clock.now, recognizer: backend)
            try await h.jobs.transition(id, now: h.clock.now) { $0.state = scenario == "paused" ? .paused : .failed }
            if scenario == "saved" { h.checkpoints.save(id, .saved(doneMs: 100, totalMs: 1000, words: 1)) }
            if scenario == "corrupt" { h.checkpoints.save(id, .mismatch) }
            let existing = await h.job(id)
            #expect(await !h.coordinator.adoptsSelectedRecognizer(existing), "Preserve \(scenario)")
            _ = await h.coordinator.enqueue(id, kind: kind, language: "en-US")
            #expect(await h.job(id)?.recognizer == backend)
        }
    }
}
