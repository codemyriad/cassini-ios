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
        #expect(AutomaticTitle.draft(for: Self.solar, language: "nl") == nil, "a language that is named wins over the words")
    }

    /// Parakeet says `und` for all its languages: every text here repeats a pair, so only the gate keeps it out. The
    /// `und` cases of the cross-app title vectors (D-1531).
    @Test(arguments: [
        "Ik denk dat we de planning morgen moeten bijwerken. Ik denk dat we deze week de nieuwe versie kunnen testen.",
        "Je pense que nous avons besoin de nouveaux serveurs demain. Je pense que nous avons choisi le bon budget pour la semaine.",
        "Creo que los paneles solares funcionan bien hoy. Creo que los paneles solares son una buena opcion para la oficina.",
        "Eu acho que a gente precisa revisar os contratos novos. Eu acho que a gente precisa fechar o cronograma antes de sexta."
    ])
    func undeterminedWordsInAnotherLanguageKeepTheDatedDefault(text: String) {
        #expect(AutomaticTitle.draft(for: Self.script([text]), language: "en") != nil)
        for tag in ["und", "", "und-Latn"] { #expect(AutomaticTitle.draft(for: Self.script([text]), language: tag) == nil) }
    }

    @Test(arguments: [
        ("The solar panels. And solar panels. The of alpha beta.", "solar panels"), // 4 of 10 words.
        ("The solar panels. And solar panels. The of alpha beta gamma.", nil),
        ("Il contratto nuovo. Quindi contratto nuovo. Il di alfa beta.", "contratto nuovo"),
        ("Il contratto nuovo. Quindi contratto nuovo. Il di alfa beta gamma.", nil)
    ] as [(String, String?)])
    func undeterminedEnglishAndItalianNeedFortyPercentFiller(text: String, expected: String?) {
        #expect(AutomaticTitle.draft(for: Self.script([text]), language: "und") == expected)
    }
}
