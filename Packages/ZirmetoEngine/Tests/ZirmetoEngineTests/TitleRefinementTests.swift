import Foundation
import Synchronization
import Testing
import ZirmetoNotebook
@testable import ZirmetoEngine

/// Which model may refine a title (D-1488, the write vectors of D-1531).
@Suite struct TitleRefinementPolicyTests {
    private func model(_ id: String = "tiny", path: TitleRefinementModel.Path = .titleOnly, bytes: Int64? = 229_000_000,
                       consented: Bool = true, installed: Bool = true, pinned: Bool = true, fits: Bool = true) -> TitleRefinementModel {
        TitleRefinementModel(id: id, path: path, additionalBytes: bytes, consented: consented, installed: installed,
                             pinned: pinned, fits: fits, contextSize: 4096) { throw CancellationError() }
    }

    @Test func onlyAChosenInstalledPinnedModelThatFitsMayRun() {
        #expect(TitleRefinementPolicy.isEligible(model()))
        #expect(!TitleRefinementPolicy.isEligible(model(consented: false)))
        #expect(!TitleRefinementPolicy.isEligible(model(installed: false)))
        #expect(!TitleRefinementPolicy.isEligible(model(pinned: false)))
        #expect(!TitleRefinementPolicy.isEligible(model(fits: false)))
    }

    @Test func aTitleOnlyModelStaysUnderTheCeilingAndItsSizeIsKnown() {
        #expect(TitleRefinementPolicy.isEligible(model(bytes: 600_000_000)))
        #expect(!TitleRefinementPolicy.isEligible(model(bytes: 600_000_001)))
        #expect(!TitleRefinementPolicy.isEligible(model(bytes: nil)))
        #expect(!TitleRefinementPolicy.isEligible(model(bytes: 0)))
    }

    @Test func theSummaryModelIsReusedOnlyWhenNothingMoreIsDownloaded() {
        #expect(TitleRefinementPolicy.isEligible(model(path: .existingTier, bytes: 0)))
        #expect(!TitleRefinementPolicy.isEligible(model(path: .existingTier, bytes: 1)))
    }

    @Test func theSmallestFootprintComesFirst() {
        let tier = model("tier", path: .existingTier, bytes: 0), stretch = model("stretch", bytes: 533_000_000)
        #expect(TitleRefinementPolicy.choose([tier, stretch, model()])?.id == "tiny")
        #expect(TitleRefinementPolicy.choose([tier, stretch, model(installed: false)])?.id == "stretch")
        #expect(TitleRefinementPolicy.choose([tier])?.id == "tier")
        #expect(TitleRefinementPolicy.choose([]) == nil)
    }
}

@Suite struct TitleRefinementServiceTests {
    /// Answers with `reply`; while `held`, each call waits until it is cancelled or released.
    private final class Backend: LocalLLMBackend {
        let modelName = "tiny"
        let reply: String
        let calls = Mutex(0)
        let loads = Mutex(0)
        let prompts = Mutex<[String]>([])
        let onCall: @Sendable () async throws -> Void
        init(_ reply: String = #"{"candidates":[],"best_title":"Harbor Rollout Plan"}"#, onCall: @escaping @Sendable () async throws -> Void = {}) {
            self.reply = reply; self.onCall = onCall
        }
        func complete(_ request: LocalLLMCompletionRequest) async throws -> LocalLLMCompletionResponse {
            calls.withLock { $0 += 1 }
            prompts.withLock { $0.append(request.messages[1].content) }
            try await onCall()
            return LocalLLMCompletionResponse(content: reply)
        }
    }

    private struct Harness {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let notes: NoteStore
        let suspended = SuspendedFlag()
        let budget = NativeBudget()
        init() throws { notes = try NoteStore(root: root) }

        func service(_ backend: Backend, installed: Bool = true) -> TitleRefinementService {
            let model = TitleRefinementModel(id: "tiny", path: .titleOnly, additionalBytes: 229_000_000, consented: true,
                                             installed: installed, pinned: true, fits: true, contextSize: 8192) {
                backend.loads.withLock { $0 += 1 }
                return backend
            }
            return TitleRefinementService(notes: notes, models: { [model] }, isSuspended: { [suspended] in suspended.value }, budget: budget)
        }

        func add(_ title: String = "Voice note", source: NoteTitleSource = .meetingWindow, draft: String? = "Harbor rollout",
                 change: (inout Note) -> Void = { _ in }) async throws -> UUID {
            var note = Note(title: title)
            note.titleSource = source
            note.applyDraftTitle(draft)
            note.status = .ready; note.language = "en-US"
            note.speakers = [NoteSpeaker(id: "a", name: "Elena"), NoteSpeaker(id: "tv", name: "Radio", background: true)]
            note.transcript = [
                TranscriptSegment(text: "We should review the Harbor rollout plan.", start: 0, end: 4, speakerID: "a"),
                TranscriptSegment(text: "Traffic on the ring road.", start: 4, end: 6, speakerID: "tv")
            ]
            change(&note)
            try await notes.save(note)
            return note.id
        }

        func title(_ id: UUID) async -> String? { await notes.note(id)?.title }
    }

    private final class SuspendedFlag: Sendable {
        private let flag = Mutex(false)
        var value: Bool { flag.withLock { $0 } }
        func set(_ value: Bool) { flag.withLock { $0 = value } }
    }

    @Test func aDraftIsRefinedOnceAndReadsOnlyTheMeeting() async throws {
        let h = try Harness(), backend = Backend(), service = h.service(backend)
        defer { try? FileManager.default.removeItem(at: h.root) }
        let id = try await h.add()
        await service.conditionsChanged(); await service.settle()
        let note = try #require(await h.notes.note(id))
        #expect(note.title == "Harbor Rollout Plan" && note.titleSource == .meetingWindow && note.titleGeneration == .refined)
        let prompt = try #require(backend.prompts.withLock { $0.first })
        #expect(prompt.contains("Elena: We should review the Harbor rollout plan."))
        #expect(!prompt.contains("Radio") && !prompt.contains("ring road"), "background voices are no part of the meeting")
        await service.conditionsChanged(); await service.settle()
        #expect(backend.calls.withLock { $0 } == 1)
        #expect(!h.budget.isHeld)
    }

    @Test func titlesThatAreNotZirmetosAreNeverSentToTheModel() async throws {
        let h = try Harness(), backend = Backend(), service = h.service(backend)
        defer { try? FileManager.default.removeItem(at: h.root) }
        let mine = try await h.add("Mine", source: .user)
        _ = try await h.add { $0.trashedAt = Date() }
        _ = try await h.add { $0.transcript = [] }
        _ = try await h.add { $0.applyRefinedTitle("Refined already") }
        await service.conditionsChanged(); await service.settle()
        #expect(backend.calls.withLock { $0 } == 0 && backend.loads.withLock { $0 } == 0, "no model is even loaded")
        #expect(await h.title(mine) == "Mine")
    }

    @Test func withoutAnInstalledModelTheDraftStays() async throws {
        let h = try Harness(), backend = Backend(), service = h.service(backend, installed: false)
        defer { try? FileManager.default.removeItem(at: h.root) }
        let id = try await h.add()
        await service.conditionsChanged(); await service.settle()
        #expect(await h.title(id) == "Harbor rollout")
        #expect(backend.loads.withLock { $0 } == 0)
    }

    @Test func aRenameWhileTheModelWritesWins() async throws {
        let h = try Harness()
        defer { try? FileManager.default.removeItem(at: h.root) }
        let id = try await h.add()
        let service = h.service(Backend(onCall: { [notes = h.notes] in _ = try await notes.mutate(id) { $0.rename(to: "Mine") } }))
        await service.conditionsChanged(); await service.settle()
        #expect(await h.title(id) == "Mine")
    }

    @Test func aTitleForWordsThatChangedMeanwhileIsDropped() async throws {
        let h = try Harness()
        defer { try? FileManager.default.removeItem(at: h.root) }
        let id = try await h.add()
        let edits = Mutex(0)
        let backend = Backend(onCall: { [notes = h.notes] in
            guard edits.withLock({ $0 += 1; return $0 }) == 1 else { throw CancellationError() }
            _ = try await notes.mutate(id) { $0.transcript = [TranscriptSegment(text: "Other words entirely here.", start: 0, end: 1)] }
        })
        let service = h.service(backend)
        await service.conditionsChanged(); await service.settle()
        #expect(await h.title(id) == "Harbor rollout")
        #expect(edits.withLock { $0 } == 2, "the new words are tried on their own")
    }

    @Test func anAnswerWithoutAUsableTitleIsNotAskedForAgain() async throws {
        let h = try Harness(), backend = Backend(#"{"candidates":["Update"],"best_title":"Weekly Sync"}"#), service = h.service(backend)
        defer { try? FileManager.default.removeItem(at: h.root) }
        let id = try await h.add()
        for _ in 0..<3 { await service.conditionsChanged(); await service.settle() }
        #expect(await h.title(id) == "Harbor rollout")
        #expect(backend.calls.withLock { $0 } == 1)
    }

    /// Transcription waits until the model is released, and the interrupted title is made after it.
    @Test(.timeLimit(.minutes(1))) func transcriptionStopsTheModelAndTheTitleIsMadeAfterwards() async throws {
        let h = try Harness()
        defer { try? FileManager.default.removeItem(at: h.root) }
        let id = try await h.add()
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let first = Mutex(true)
        let service = h.service(Backend(onCall: {
            guard first.withLock({ let was = $0; $0 = false; return was }) else { return }
            start.yield()
            while true { try await Task.sleep(for: .seconds(3600)) } // Ends only by its cancellation.
        }))
        await service.conditionsChanged()
        for await _ in started { break }
        #expect(h.budget.isHeld)
        await service.beginPreemption()
        #expect(!h.budget.isHeld, "the native memory is free before the audio work starts")
        await service.conditionsChanged(); await service.settle()
        #expect(await h.title(id) == "Harbor rollout", "nothing runs during the audio work")
        await service.endPreemption(); await service.settle()
        #expect(await h.title(id) == "Harbor Rollout Plan")
    }

    @Test func nothingRunsWhileTheDeviceCannotSpareIt() async throws {
        let h = try Harness(), service = h.service(Backend())
        defer { try? FileManager.default.removeItem(at: h.root) }
        let id = try await h.add()
        h.suspended.set(true)
        await service.conditionsChanged(); await service.settle()
        #expect(await h.title(id) == "Harbor rollout")
        h.suspended.set(false)
        await service.conditionsChanged(); await service.settle()
        #expect(await h.title(id) == "Harbor Rollout Plan")
    }
}
