import Foundation
import Testing
import CassiniEngineTesting
import CassiniNotebook
@testable import CassiniEngine

/// The zero-download draft a finished transcription gives its note (D-1488).
@Suite struct AutomaticTitleJobTests {
    typealias Harness = TranscriptionJobTests.Harness

    /// `texts` one after another over the harness's 70 s: a job whose words stop earlier fails as a file cut short.
    private static func script(_ texts: [String]) -> [TranscriptSegment] {
        let step = 70 / Double(texts.count)
        return texts.enumerated().map { TranscriptSegment(text: $1, start: Double($0) * step, end: Double($0 + 1) * step) }
    }

    private static let solar = script(["Okay so, solar panels first.", "The solar panels are late.", "Yeah, I think you know."])

    private func transcribed(_ script: [TranscriptSegment] = solar, source: NoteTitleSource = .meetingWindow) async throws -> (Harness, Note) {
        let h = try await Harness(script: script)
        try await h.notes.mutate(h.noteID) { $0.titleSource = source }
        let (outcome, _) = await h.run()
        #expect(outcome == .done)
        return (h, try #require(await h.note()))
    }

    @Test func aRecordingWithItsDefaultTitleGetsADraftWithItsWords() async throws {
        let (_, note) = try await transcribed()
        #expect(note.title == "solar panels")
        #expect(note.titleSource == .meetingWindow && note.titleGeneration == .instant)
    }

    @Test func thePersonsTitleIsKept() async throws {
        let (_, note) = try await transcribed(source: .user)
        #expect(note.title == "Meeting" && note.titleSource == .user && note.titleGeneration == nil)
    }

    @Test func wordsWithoutARecurringTopicKeepTheDatedDefault() async throws {
        let (_, note) = try await transcribed(Self.script(["Okay yeah.", "Okay yeah.", "One topic only."]))
        #expect(note.title == "Meeting" && note.titleGeneration == nil)
    }

    @Test func aRenameBetweenRunsIsKeptAndADraftIsNotRedrafted() async throws {
        let (h, _) = try await transcribed()
        let other = TranscriptionJobTests.ScriptedTranscriber(script: Self.script(["Battery pack.", "Battery pack."]), total: 70, status: .ready)
        #expect(await h.run(kind: .transcribeAgain, using: other).outcome == .done)
        #expect(await h.note()?.title == "solar panels")
        try await h.notes.mutate(h.noteID) { $0.rename(to: "Mine") }
        #expect(await h.run(kind: .transcribeAgain).outcome == .done)
        #expect(await h.note()?.title == "Mine")
    }

    @Test func onlyWordsWhoseFillerIsKnownAreDrafted() {
        #expect(AutomaticTitle.draft(for: Self.solar, language: "en-GB") == "solar panels")
        #expect(AutomaticTitle.draft(for: Self.solar, language: "und") == "solar panels")
        #expect(AutomaticTitle.draft(for: Self.solar, language: "fr-FR") == nil)
        let french = Self.script(Array(repeating: "Je pense que nous avons les panneaux pour vous dans cette ville.", count: 6))
        #expect(AutomaticTitle.draft(for: french, language: "und") == nil, "the words say the language when the recognizer does not")
    }
}
