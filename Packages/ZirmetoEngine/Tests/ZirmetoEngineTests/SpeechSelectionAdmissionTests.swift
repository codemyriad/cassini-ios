import Foundation
import Testing
import ZirmetoEngine
import ZirmetoEngineTesting
import ZirmetoNotebook

@MainActor private final class AdmissionChoice {
    var recognizer = "whistle"
    var checks: [String?] = []
}

@MainActor @Suite struct SpeechSelectionAdmissionTests {
    @Test func staleSpeakerRetryCannotChangeANewerTranscriptionOrClearItsHold() async throws {
        for olderAllowed in [true, false] {
            let choice = AdmissionChoice()
            let gate = AsyncStream<Void>.makeStream()
            let h = try QueueHarness(recognizerChoice: { choice.recognizer }, consentForRecognizer: { _ in
                ModelConsent(unavailability: { _, _ in nil }) { kind, _ in
                    guard kind == .speakersOnly else { return !olderAllowed }
                    choice.checks.append(choice.recognizer)
                    for await _ in gate.stream { break }
                    return olderAllowed
                }
            })
            defer { gate.continuation.finish(); h.tearDown() }
            try await h.start(visible: false)
            h.settings.queueHold = .system
            let id = try await h.note("Document")
            try await h.jobs.enqueue(id, kind: .speakersOnly, language: nil, now: h.clock.now)
            try await h.jobs.transition(id, now: h.clock.now) { $0.state = .failed; $0.failure = .model }
            let older = Task { await h.coordinator.transcribe(id, kind: .speakersOnly) }
            try await h.waitUntil("speaker request is awaiting consent") { !choice.checks.isEmpty }
            choice.recognizer = SpeechRecognizer.cohereNano.rawValue
            let expected: TranscribeOutcome = olderAllowed ? .needsConsent : .queued(changed: true)
            #expect(await h.coordinator.transcribe(id, intent: .newVersion) == expected)
            let newer = try #require(await h.job(id))
            #expect(newer.kind == .transcribeAgain && newer.recognizer == choice.recognizer)
            h.settings.queueHold = .user
            gate.continuation.yield(())
            #expect(await older.value == .queued(changed: false))
            #expect(await h.job(id) == newer)
            #expect(h.settings.queueHold == .user)
        }
    }

    @Test func verificationDuringConsentOnlyChangesTheNextJob() async throws {
        let choice = AdmissionChoice()
        let gate = AsyncStream<Void>.makeStream()
        let h = try QueueHarness(recognizerChoice: { choice.recognizer }, consentForRecognizer: { identity in
            ModelConsent(unavailability: { _, _ in
                choice.checks.append(identity)
                if choice.checks.count == 1 { for await _ in gate.stream { break } }
                return nil
            }) { _, _ in true }
        })
        defer { gate.continuation.finish(); h.tearDown() }
        try await h.start(visible: false)
        let first = try await h.note("First meeting"), next = try await h.note("Next meeting")
        let request = Task { await h.coordinator.transcribe(first) }
        try await h.waitUntil("the first model is checked") { choice.checks.count == 1 }
        choice.recognizer = "parakeet" // Installed and verified while the first request awaits consent.
        gate.continuation.yield(())
        #expect(await request.value == .queued(changed: true))
        #expect(await h.job(first)?.recognizer == "whistle")
        #expect(await h.coordinator.transcribe(next) == .queued(changed: true))
        #expect(await h.job(next)?.recognizer == "parakeet")
        #expect(choice.checks == ["whistle", "parakeet"])
    }
}
