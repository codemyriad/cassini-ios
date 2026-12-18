import Foundation
import Testing
@testable import ZirmetoEngine
import ZirmetoEngineTesting
import ZirmetoNotebook

@MainActor @Suite(.serialized) struct RecognizerRetryTests {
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
