import XCTest
import CassiniEngine
import CassiniEngineTesting
import CassiniNotebook
#if canImport(FoundationModels)
import FoundationModels
#endif
@testable import Cassini

/// The app runs Apple's model on the note a transcription just finished (D-1539). The rules are in
/// `AppleTitleRefinerTests`.
@MainActor final class AppleTitlesTests: XCTestCase {
    private let refined = "Harbor rollout and battery suppliers"

    private func transcribed(_ source: NoteTitleSource, model: AppleTitleModel?) async throws -> (TestGraph, UUID) {
        let words = [TranscriptSegment(text: "We should review the Harbor rollout and the battery suppliers, and then we can talk about what is "
            + "next for this and who will do it.", start: 0, end: 2)]
        let test = TestGraph(transcriber: FakeTranscriber(.returns(words, total: 2)), appleTitleModel: model)
        var note = Note(title: "Voice note 8 Oct, 09:41", audioFilename: "audio.caf")
        note.titleSource = source
        note.duration = 2
        try NoteRepository(root: test.root).save(note)
        try Data().write(to: test.root.appendingPathComponent(note.id.uuidString).appendingPathComponent("audio.caf"))
        test.graph.settings.recordConsent()
        test.graph.settings.identifySpeakers = false
        await test.graph.start()
        _ = test.graph.becameActive()
        _ = await test.graph.processing.transcribe(note.id)
        return (test, note.id)
    }

    private func model(_ availability: AppleTitleModel.Availability = .available, onAsk: @escaping @Sendable () -> Void = {}) -> AppleTitleModel {
        AppleTitleModel(availability: { availability }, supports: { _ in true }) { [refined] _ in onAsk(); return refined }
    }

    func testAFinishedTranscriptionGetsItsTitle() async throws {
        let (test, id) = try await transcribed(.meetingWindow, model: model()); defer { test.tearDown() }
        await waitUntil { test.graph.library.note(id)?.titleGeneration == .refined }
        XCTAssertEqual(test.graph.library.note(id)?.title, refined)
        XCTAssertEqual(test.graph.library.note(id)?.titleSource, .meetingWindow)
    }

    func testThePersonsTitleAndADeviceWithoutTheModelKeepTheirs() async throws {
        let cases: [(NoteTitleSource, AppleTitleModel?)] = [
            (.user, model { XCTFail("asked for a title of the person's") }),
            (.meetingWindow, model(.notEnabled) { XCTFail("asked a model that is off") }), (.meetingWindow, nil)
        ]
        for (source, model) in cases {
            let (test, id) = try await transcribed(source, model: model); defer { test.tearDown() }
            await waitUntil { test.graph.library.note(id)?.status == .ready && test.graph.processing.state.running == nil }
            XCTAssertEqual(test.graph.appleTitles == nil, model == nil)
            XCTAssertEqual(test.graph.library.note(id)?.title, "Voice note 8 Oct, 09:41")
        }
    }

    /// The live model exists exactly where iOS has the framework, and no test graph has it.
    func testTheSystemModelNeedsIOS26() {
        if #available(iOS 26.0, *) { XCTAssertNotNil(AppleTitleModel.system) } else { XCTAssertNil(AppleTitleModel.system) }
    }

    #if canImport(FoundationModels)
    func testEachSystemAvailabilityIsKnown() throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("iOS 26") }
        typealias Availability = AppleTitleModel.Availability
        XCTAssertEqual(Availability(.available), .available)
        XCTAssertEqual(Availability(.unavailable(.deviceNotEligible)), .deviceNotEligible)
        XCTAssertEqual(Availability(.unavailable(.appleIntelligenceNotEnabled)), .notEnabled)
        XCTAssertEqual(Availability(.unavailable(.modelNotReady)), .notReady)
    }
    #endif

    private func waitUntil(timeout: Duration = .seconds(30), _ condition: @MainActor () -> Bool) async {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !condition() && clock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), "timed out")
    }
}
