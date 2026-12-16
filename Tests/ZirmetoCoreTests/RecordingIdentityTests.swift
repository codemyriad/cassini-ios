import Foundation
import Testing
@testable import ZirmetoCore

@Suite struct RecordingIdentityTests {
    private func fixture(_ name: String) throws -> URL {
        try #require(Bundle.module.url(forResource: "identity-" + name, withExtension: "opus", subdirectory: "identity"))
    }

    @Test func sharedRecordingsKeepTheSameMeeting() throws {
        let legacy = ZirmetoDocument.read(try fixture("legacy"))
        let current = ZirmetoDocument.read(try fixture("zirmeto"))
        let edited = ZirmetoDocument.read(try fixture("edited"))
        for document in [legacy, current, edited] {
            #expect(document.state == .ok)
            #expect(document.speakerLabel("spk-1") == "Sam")
            #expect(document.speakerLabel("spk-2") == "Robin")
            #expect(document.manifest?["integrity"] == legacy.manifest?["integrity"])
            let meeting = try #require(document.manifest?["meeting"]?.object)
            #expect(meeting["id"] == legacy.manifest?["meeting"]?.object?["id"])
            #expect(meeting["startedAt"] == .string("2026-11-23T14:36:00+01:00"))
            let first = document.title == "Revised schedule" ? "Buongiorno, José!" : "Ciao, José!"
            #expect(document.selected()?.transcript?.words == [
                Word("spk-1", 1000, 4000, first), Word("spk-2", 4500, 8000, "Bonjour, ça va ?")
            ])
        }
        #expect(current.manifest?["x"] == legacy.manifest?["x"])
        #expect(current.title == "Project sync")
        #expect(edited.title == "Revised schedule")
    }

    @Test func editedExportMatchesTheSharedRevision() throws {
        let audio = Array(try Data(contentsOf: fixture("zirmeto")))
        var source = ZirmetoDocument.read(audio)
        let expected = ZirmetoDocument.read(try fixture("edited"))
        var words = try #require(source.selected()?.transcript)
        words.words[0] = Word("spk-1", 1000, 4000, "Buongiorno, José!")
        var x = try #require(source.manifest?["x"]?.object)
        var details = try x.object("codemyriad.io")
        var meeting = try details.object("meeting")
        meeting["title"] = .string("Revised schedule")
        details["meeting"] = .object(meeting)
        details["revision"] = .int(5)
        x["codemyriad.io"] = .object(details)
        source.manifest?["x"] = .object(x)
        let bytes = try ZirmetoDocument.create(audio, transcript: words, title: "Revised schedule",
            processing: JSONObject(), speakerLabels: ["spk-1": "Sam", "spk-2": "Robin"], carrying: source)
        let result = ZirmetoDocument.read(bytes)
        #expect(result.state == .ok)
        #expect(result.title == expected.title)
        #expect(result.selected()?.transcript == expected.selected()?.transcript)
        #expect(result.manifest?["x"] == expected.manifest?["x"])
        #expect(result.manifest?["integrity"] == expected.manifest?["integrity"])
        #expect(!result.comments.contains { ZirmetoDocument.tagName($0).hasPrefix("ZIRMETO_") })
        #expect(result.comments.contains("CASSINI_FORMAT=" + ZirmetoDocument.format))
    }

    @Test func selectsOneWholeFamilyAndRewritesOnlyLegacy() throws {
        let source = try fixture("zirmeto")
        let current = ZirmetoDocument.read(source)
        let edited = ZirmetoDocument.read(try fixture("edited"))
        let legacy = edited.comments.filter { $0.hasPrefix("CASSINI_") }
        let incomplete = current.comments.filter { !$0.hasPrefix("ZIRMETO_TX_MAIN_PAYLOAD_000=") }
        func mixed(_ tags: [String]) throws -> ZirmetoDocument {
            let out = ArraySink()
            _ = try OggOpus.rewrite(ArraySource(Array(try Data(contentsOf: source))),
                                    tags: ZirmetoDocument.tagsPacket(tags), to: out)
            return ZirmetoDocument.read(out.bytes)
        }
        for comments in [current.comments + legacy, legacy + current.comments] {
            #expect(try mixed(comments).title == current.title)
        }
        #expect(try mixed(incomplete + legacy).title == edited.title)
        let corrupt = current.comments.map { $0.hasPrefix("ZIRMETO_PAYLOAD_SHA256=") ? "ZIRMETO_PAYLOAD_SHA256=bad" : $0 }
        #expect(try mixed(legacy + corrupt).title == edited.title)
        let loneChunk = legacy.filter { $0.hasPrefix("CASSINI_TX_MAIN_PAYLOAD_000=") }
        #expect(try mixed(incomplete + loneChunk).state == .invalidMetadata)

        var input = try mixed(current.comments + legacy + ["zIrMeTo_unknown=x", "cassini_private=y", "ARTIST=Sam"])
        input.opaqueComments.append(Array("Zirmeto_private=".utf8) + [0xff])
        try withTemporaryDirectory { dir in
            let target = dir.appendingPathComponent("rewrite.opus")
            let result = try ZirmetoDocument.retitle(source, existing: input, title: edited.title, target: target)
            #expect(result.title == edited.title)
            #expect(result.selected()?.transcript == current.selected()?.transcript)
            #expect(result.manifest?["integrity"] == edited.manifest?["integrity"])
            #expect(result.comments.contains("ARTIST=Sam"))
            #expect(result.opaqueComments.isEmpty)
            let names = result.comments.map { ZirmetoDocument.tagName($0) }
            #expect(!names.contains { $0.hasPrefix("ZIRMETO_") || $0 == "CASSINI_PRIVATE" })
            #expect(names.contains("CASSINI_TX_MAIN_PAYLOAD_000"))
        }
    }
}
