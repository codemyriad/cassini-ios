import Foundation
import Testing
@testable import ZirmetoNotebook

@Suite struct NoteTitleProvenanceTests {
    private func recorded() -> Note {
        var note = Note(title: "Voice note 8 Oct, 09:41")
        note.titleSource = .meetingWindow
        return note
    }

    @Test func aDraftReplacesOnlyTheDatedDefault() {
        var note = recorded()
        note.applyDraftTitle(nil)
        note.applyDraftTitle("  ")
        #expect(note == { var same = recorded(); same.id = note.id; same.createdAt = note.createdAt; same.meetingTime = note.meetingTime; return same }())
        note.applyDraftTitle("Solar panels")
        #expect(note.title == "Solar panels" && note.titleSource == .meetingWindow && note.titleGeneration == .instant)
        note.applyDraftTitle("Battery pack")
        #expect(note.title == "Solar panels", "transcribing again never redrafts")
    }

    @Test func aRefinementReplacesADefaultADraftAndAnEarlierRefinement() {
        var note = recorded()
        note.applyRefinedTitle("Solar panel costs")
        #expect(note.title == "Solar panel costs" && note.titleGeneration == .refined)
        note.applyRefinedTitle("Solar panel budget")
        #expect(note.title == "Solar panel budget")
        note.applyRefinedTitle("")
        note.applyDraftTitle("Solar panels")
        #expect(note.title == "Solar panel budget" && note.titleGeneration == .refined)
    }

    @Test func nothingGeneratedReplacesThePersonsTitle() {
        var note = recorded()
        note.applyDraftTitle("Solar panels")
        note.rename(to: "Mine")
        #expect(note.titleSource == .user && note.titleGeneration == nil)
        note.applyDraftTitle("Solar panels"); note.applyRefinedTitle("Solar panel costs")
        #expect(note.title == "Mine")
    }

    @Test func theRecordingFieldsDefaultStaysZirmetos() {
        var note = recorded()
        note.setRecordingTitle("Standup", defaultTitle: "Voice note")
        #expect(note.titleSource == .user)
        note.setRecordingTitle("Voice note", defaultTitle: "Voice note")
        #expect(note.titleSource == .meetingWindow)
    }

    @Test func provenanceRoundTrips() throws {
        var note = recorded()
        note.applyDraftTitle("Solar panels")
        let data = try JSONEncoder().encode(note)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["titleSource"] as? String == "meeting-window")
        #expect(object["titleGeneration"] as? String == "instant")
        #expect(try JSONDecoder().decode(Note.self, from: data) == note)
    }

    /// A note of an earlier build, or of a newer one with another source, is never drafted over.
    @Test(arguments: ["", #""titleSource":"calendar","titleGeneration":"instant","#,
                      #""titleSource":"user","titleGeneration":"instant","#])
    func missingOrUnknownProvenanceProtectsTheTitle(fields: String) throws {
        let json = #"{"schemaVersion":2,"id":"\#(UUID())","title":"Voice note 8 Oct, 09:41",\#(fields)"createdAt":0,"audioFilename":"a.m4a","audio":{"plain":{}},"origin":"recorded"}"#
        var note = try JSONDecoder().decode(Note.self, from: Data(json.utf8))
        #expect(note.titleSource == .user && note.titleGeneration == nil)
        note.applyDraftTitle("Solar panels"); note.applyRefinedTitle("Solar panel costs")
        #expect(note.title == "Voice note 8 Oct, 09:41")
    }

    @Test func anImportsOwnNameIsThePersons() {
        func imported(_ name: String?) -> Note {
            ImportedNote.make(id: UUID(), displayName: name, fallbackTitle: "Imported audio", sha256: "a", importedAt: Date(),
                              audio: ImportedAudio(filename: "source.m4a", duration: 1))
        }
        #expect(imported("Board meeting.m4a").titleSource == .user)
        #expect(imported(nil).title == "Imported audio")
        #expect(imported(nil).titleSource == .meetingWindow, "a nameless file has no title to protect")
    }
}
