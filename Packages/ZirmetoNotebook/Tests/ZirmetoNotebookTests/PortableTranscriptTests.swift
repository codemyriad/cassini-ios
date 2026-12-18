import CryptoKit
import Foundation
import Testing
import ZirmetoCore
@testable import ZirmetoNotebook

@Test func anEmptyPlaceholderCannotClaimAnUnfinishedOrUnboundResult() throws {
    let words = Transcript([], language: "und")
    #expect(words.json() == #"{"format":"cassini.words.v1","language":"und","wordCount":0,"items":[]}"#)
    let file = try ZirmetoDocument.create(PortableFixtures.silence(), transcript: words,
                                         title: "Test", processing: JSONObject(), existing: nil, transcriptStyle: .clean)
    let verified = ZirmetoDocument.read(file)
    #expect(PortableTranscript(verified)?.selected?.writingDown?.transcriptStyle == .clean)
    let cases: [(String, Bool, TranscriptStyle?)] = [
        ("done", true, .clean), ("failed", true, nil), ("running", true, nil), ("done", false, nil)
    ]
    for (status, bound, expected) in cases {
        var doc = verified
        var x = try #require(doc.manifest?["x"]?.object)
        let source = try x.object("gocassini.com")
        var native = try JSON.parseObject("""
            {"schema":1,"meeting":{"transcript":{"status":"\(status)"},"recordingDetails":{"writingDown":{"transcriptStyle":"clean"}}}}
            """)
        if bound {
            var meeting = try native.object("meeting")
            meeting["recordingDetails"] = source["recordingDetails"]
            native["meeting"] = .object(meeting)
            native["transcriptStylePayloads"] = source["transcriptStylePayloads"]
        }
        x["codemyriad.io"] = .object(native)
        doc.manifest?["x"] = .object(x)
        let selected = try #require(PortableTranscript(doc)?.selected)
        #expect(selected.writingDown?.transcriptStyle == expected)
    }
}

@Test func identicalWordsInDifferentStylesKeepTheirOwnVersionsAndDetails() throws {
    let words = Transcript([Word("s", 0, 100, "Hello.")], language: "en")
    var file = try PortableFixtures.silence()
    var prior: ZirmetoDocument?
    for style: TranscriptStyle? in [.clean, .verbatim, nil] {
        file = try ZirmetoDocument.create(file, transcript: words, title: "Test", processing: JSONObject(),
                                          existing: prior, transcriptStyle: style)
        let doc = ZirmetoDocument.read(file)
        #expect(doc.state == .ok)
        #expect(doc.manifest?["x"]?.object?["codemyriad.io"] == nil)
        #expect(PortableTranscript(doc)?.selected?.writingDown?.transcriptStyle == style)
        prior = doc
    }
    let document = try #require(prior)
    let imported = try #require(PortableTranscript(document))
    #expect(imported.versions.map { $0.writingDown?.transcriptStyle } == [.clean, .verbatim, nil])
    var note = Note(title: "Versions")
    note.versions = imported.versions
    for version in imported.versions {
        note.selectVersion(version.id)
        note = try JSONDecoder().decode(Note.self, from: JSONEncoder().encode(note))
        #expect(note.recordingDetails?.writingDown == version.writingDown)
        let facts = DocumentInfoFacts.of(note, provenance: nil, fileBytes: nil, speechModels: [:])
        #expect(facts.transcriptStyle == version.writingDown?.transcriptStyle)
        #expect(note.versions?.count == 3)
    }
    let json = try JSON.parseObject(String(decoding: JSONExport.data(note, version: imported.versions[0]), as: UTF8.self))
    #expect(json["recordingDetails"]?.object?["writingDown"]?.object?["transcriptStyle"] == .string("clean"))
}

@Test func portableImportPreservesVerifiedWordsAndOriginal() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".opus")
    defer { try? FileManager.default.removeItem(at: url) }
    let head = Array("OpusHead".utf8) + [1, 1, 0, 0, 0x80, 0xBB, 0, 0, 0, 0, 0]
    let tags = ZirmetoDocument.tagsPacket(["X_CUSTOM=keep=me"])
    let audio = try OggOpus.mux(OggOpus.Stream(head: head, tags: tags, audio: [[0xF8, 0xFF, 0xFE]], finalGranule: 960, validFraming: true), tags: tags)
    let transcript = Transcript([Word("spk_1", 0, 15, "Hello"), Word("spk_2", 5, 20, "there.")], language: "en")
    let original = Data(try ZirmetoDocument.create(audio, transcript: transcript, title: "Portable note", processing: JSONObject(), speakerLabels: ["spk_1": "Alex", "spk_2": "Sam"]))
    try original.write(to: url)
    let imported = try #require(PortableTranscript.read(from: url))
    #expect(imported.title == "Portable note")
    #expect(imported.language == "en")
    #expect(imported.segments.map(\.text) == ["Hello", "there."])
    #expect(imported.segments.map(\.speaker) == ["Alex", "Sam"])
    #expect(imported.segments.map(\.start) == [0, 0.005])
    #expect(try Data(contentsOf: url) == original)
    #expect(imported.speakers.map(\.id) == ["spk_1", "spk_2"])
    var note = Note(title: "Renamed portable note")
    note.transcript = imported.segments; note.speakers = imported.speakers
    note.renameSpeaker("spk_1", name: "Alice")
    note.transcript[1].text = "Edited reply"; note.transcript[1].words = []
    let output = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".opus")
    defer { try? FileManager.default.removeItem(at: output) }
    try PortableTranscript.export(note: note, opus: url, destination: output, unassignedLabel: "Unknown speaker")
    let document = ZirmetoDocument.read(output)
    #expect(document.state == .ok)
    #expect(document.title == note.title)
    #expect(document.variants.count == 2)
    #expect(document.variants.first?.transcript == transcript)
    #expect(document.speakerLabel("spk_1") == "Alice")
    #expect(document.selected()?.transcript?.words.map(\.text) == ["Hello", "Edited", "reply"])
    #expect(try OggOpus.scan(output).digest() == OggOpus.scan(url).digest())
    #expect(try Data(contentsOf: url) == original)
    #expect(PortableTranscript.read(from: output)?.versions.count == 2)
    try Data(audio).write(to: url)
    #expect(PortableTranscript.read(from: url) == nil)
    try Data("invalid".utf8).write(to: url)
    #expect(PortableTranscript.read(from: url) == nil)
}

@Test func starringStaysLocalWhenExportingAZirmetoFile() throws {
    let directory = try PortableFixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = directory.appendingPathComponent("audio.opus")
    let output = directory.appendingPathComponent("export.opus")
    let audio = Data(try PortableFixtures.silence())
    try audio.write(to: source)
    var note = Note(title: "Planning")
    note.isFavorite = true
    note.transcript = [TranscriptSegment(text: "Hello", start: 0, end: 0.5)]
    try PortableTranscript.export(note: note, opus: source, destination: output, unassignedLabel: "Unknown speaker")
    let document = ZirmetoDocument.read(output)
    #expect(document.state == .ok)
    #expect(document.manifest?["isFavorite"] == nil)
    #expect(document.manifest?["starred"] == nil)
    #expect(!document.comments.contains { $0.lowercased().contains("favorite") || $0.lowercased().contains("starred") })
    #expect(try Data(contentsOf: source) == audio)
}

@Suite struct PortableReadTests {
    private func read(_ bytes: [UInt8]) -> PortableTranscript? { PortableTranscript(ZirmetoDocument.read(bytes)) }

    @Test func plainAudioIsNotADocument() throws {
        #expect(read(try PortableFixtures.silence()) == nil)
    }

    @Test func aVerifiedDocumentKeepsItsMeeting() throws {
        let bytes = try PortableFixtures.document([Word("S1", 100, 600, "Hello.")], title: "Session", labels: ["S1": "Ada"])
        let portable = try #require(read(bytes))
        #expect(portable.state == .ok)
        #expect(portable.title == "Session")
        #expect(portable.language == "it")
        #expect(portable.duration == 1)
        #expect(portable.createdAt != nil)
        #expect(portable.speakers == [NoteSpeaker(id: "S1", name: "Ada", colourIndex: 0, provenance: .source)])
        let meetingID = try #require(portable.meetingID, "Document info shows the meeting id")
        #expect(meetingID.hasPrefix("mtg_"))
        #expect(portable.info == DocumentInfo(state: .ok, meetingID: meetingID))
    }

    @Test func theFirstReadableVariantStandsInForAnUnavailableDefault() throws {
        let first = try PortableFixtures.document([Word("S1", 0, 500, "first")], title: "Two")
        let second = try ZirmetoDocument.create(first, transcript: Transcript([Word("S1", 0, 500, "second")], language: "en"),
                                                title: "Two", processing: JSONObject(), existing: ZirmetoDocument.read(first))
        let sealed = ZirmetoDocument.read(second)
        let defaultID = try #require(sealed.defaultId)
        #expect(defaultID != "words")
        let prefix = "CASSINI_TX_" + defaultID.uppercased().replacingOccurrences(of: "-", with: "_") + "_PAYLOAD_000="
        let broken = try PortableFixtures.rewritingComments(second) { $0.uppercased().hasPrefix(prefix) ? nil : $0 }

        let portable = try #require(read(broken))

        #expect(portable.hasTranscript)
        #expect(portable.versions.map(\.portableID) == ["words"])
        #expect(portable.segments.map(\.text) == ["first"])
        #expect(portable.language == "it")
        #expect(portable.unavailableVariants.keys.sorted() == [defaultID])
        #expect(portable.unavailableVariants[defaultID]?.isEmpty == false)
    }

    @Test func brokenMetadataIsADocumentWithoutATranscript() throws {
        let bytes = try PortableFixtures.document([Word("S1", 0, 200, "a"), Word("S1", 300, 500, "test")], title: "Test")
        let broken = try PortableFixtures.rewritingComments(bytes) { $0.hasPrefix("CASSINI_PROFILE=") ? "CASSINI_PROFILE=other" : $0 }
        let portable = try #require(read(broken))
        #expect(portable.state == .invalidMetadata)
        #expect(!portable.hasTranscript)
        #expect(portable.versions.isEmpty)
        #expect(portable.title.isEmpty)
    }

    @Test func anUnreadableFileIsADocumentWithItsError() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).opus")
        let portable = try #require(PortableTranscript.read(from: missing))
        #expect(portable.state == .unreadable)
        #expect(!portable.warnings.isEmpty)
        #expect(!portable.hasTranscript)
    }

    @Test func theVendorComesFromTheOpusTags() throws {
        let directory = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("doc.opus")
        try Data(try PortableFixtures.document([Word("S1", 0, 500, "hello")], title: "T")).write(to: url)
        #expect(PortableTranscript.read(from: url)?.vendor == ZirmetoDocument.vendor)
    }
}

@Suite(.enabled(if: Conformance.available, Comment(rawValue: Conformance.missing)))
struct PortableConformanceImportTests {
    private func imported(_ vector: String) throws -> PortableTranscript {
        try #require(PortableTranscript.read(from: Conformance.vector(vector)))
    }

    @Test func aMissingChunkLeavesTheTranscriptUnavailableAndSaysWhy() throws {
        let portable = try imported("006-missing-chunk")
        #expect(portable.state == .ok)
        #expect(!portable.hasTranscript)
        #expect(portable.unavailableVariants["raw-asr"]?.contains("chunk-missing") == true)
    }

    @Test func aChunkCountCopyThatDisagreesStillGivesTheTranscript() throws {
        let portable = try imported("007-chunk-count-too-high")
        #expect([.ok, .unverified].contains(portable.state))
        #expect(portable.selected?.segments.flatMap(\.words).count == 900)
        #expect(portable.warnings.contains { $0.contains("tag-manifest-disagreement") })
    }

    @Test func staleAudioKeepsItsTranscriptAndItsWarnings() throws {
        let portable = try imported("010-stale-audio")
        #expect(portable.state == .staleAudio)
        #expect(portable.selected?.segments.flatMap(\.words).count == 900)
        #expect(portable.warnings.contains("audio-digest-mismatch"))
        #expect(portable.info.state == .staleAudio)
        #expect(DocumentTrust(portable.state) == .audioChanged)
    }

    @Test func aNewerFormatGivesNoTranscript() throws {
        let portable = try imported("015-unknown-major-version")
        #expect(portable.state == .unknownFormat)
        #expect(!portable.hasTranscript)
    }

    @Test func aDanglingTranscriptIdIsIgnored() throws {
        let portable = try imported("017-dangling-transcript-id")
        #expect([.ok, .unverified].contains(portable.state))
        #expect(portable.versions.map(\.portableID) == ["raw-asr"])
        #expect(portable.selected?.segments.flatMap(\.words).count == 3)
    }

    @Test func exportFromAStaleSourceSealsAFreshDocumentOverTheSameAudio() throws {
        let source = Conformance.vector("010-stale-audio")
        let directory = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("export.opus")
        let portable = try imported("010-stale-audio")
        var note = Note(title: "Renamed meeting")
        note.language = "it-IT"
        note.transcript = portable.segments
        note.speakers = portable.speakers
        let before = try Data(contentsOf: source)

        try PortableTranscript.export(note: note, opus: source, destination: output, unassignedLabel: "Unknown speaker")

        let exported = ZirmetoDocument.read(output)
        #expect(exported.state == .ok)
        #expect(exported.title == "Renamed meeting")
        #expect(exported.variants.count == 1)
        #expect(exported.selected()?.transcript?.language == "it-IT")
        #expect(exported.selected()?.transcript?.words.count == 900)
        #expect(exported.comments.filter { $0.uppercased().hasPrefix("TITLE=") } == ["TITLE=Renamed meeting"])
        #expect(try OggOpus.scan(output).digest() == OggOpus.scan(source).digest())
        #expect(try Data(contentsOf: source) == before)
    }

    @Test func exportFromAnUnverifiedSourceWorks() throws {
        let source = Conformance.vector("017-dangling-transcript-id")
        let directory = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("export.opus")
        var note = Note(title: "Edited")
        note.transcript = try imported("017-dangling-transcript-id").segments
        try PortableTranscript.export(note: note, opus: source, destination: output, unassignedLabel: "Unknown speaker")
        #expect(ZirmetoDocument.read(output).state == .ok)
    }
}

@Suite struct PortableExportTests {
    @Test func aNoteWithoutWordsIsRefused() throws {
        let directory = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("audio.opus")
        try Data(try PortableFixtures.silence()).write(to: source)
        #expect(throws: PortableExportError.noTranscript) {
            try PortableTranscript.export(note: Note(title: "Empty"), opus: source, destination: directory.appendingPathComponent("out.opus"),
                                          unassignedLabel: "Unknown speaker")
        }
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("out.opus").path))
    }

    /// The note's language goes into the variant as it is: no `Locale` rewriting (D53.2).
    @Test func aRenamedVerifiedSourceGetsTheNewTitleTag() throws {
        let directory = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("doc.opus")
        try Data(try PortableFixtures.document([Word("S1", 0, 500, "hello")], title: "Old")).write(to: source)
        var note = Note(title: "New title")
        note.language = "en_US"
        note.transcript = [TranscriptSegment(text: "hello", start: 0, end: 0.5, speakerID: "S1")]
        let output = directory.appendingPathComponent("out.opus")
        try PortableTranscript.export(note: note, opus: source, destination: output, unassignedLabel: "Unknown speaker")
        let exported = ZirmetoDocument.read(output)
        #expect(exported.state == .ok)
        #expect(exported.title == "New title")
        #expect(exported.variants.count == 2)
        #expect(exported.selected()?.transcript?.language == "en_US")
        #expect(exported.comments.filter { $0.uppercased().hasPrefix("TITLE=") } == ["TITLE=New title"])
    }

    /// An unverified or stale source is sealed afresh with none of its variants, but its private `x` data travels
    /// verbatim (D53.2 Q3): a fresh seal hashes the audio it covers, so trust is computed again.
    @Test(arguments: [DocumentState.staleAudio, .unverified])
    func exportFromAnUntrustedSourceCarriesItsPrivateData(state: DocumentState) throws {
        let directory = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let document = try PortableFixtures.documentWithPrivateData([Word("S1", 0, 500, "first")], title: "Note")
        let bytes = state == .staleAudio ? try PortableFixtures.staleTwin(document) : try PortableFixtures.unverifiedTwin(document)
        let source = directory.appendingPathComponent("source.opus")
        try Data(bytes).write(to: source)
        let read = ZirmetoDocument.read(source)
        try #require(read.state == state)
        var note = Note(title: "Note")
        note.transcript = [TranscriptSegment(text: "dopo", start: 0, end: 0.5, speakerID: "S1")]
        let output = directory.appendingPathComponent("export.opus")

        try PortableTranscript.export(note: note, opus: source, destination: output, unassignedLabel: "Unknown speaker", source: read)

        let exported = ZirmetoDocument.read(output)
        #expect(exported.state == .ok)
        #expect(exported.manifest?["x"]?.serialized() == read.manifest?["x"]?.serialized())
        #expect(exported.manifest?["x"]?.serialized().contains("9007199254740993") == true)
        #expect(exported.variants.map(\.id) == ["words"])
        #expect(exported.selected()?.transcript?.words.map(\.text) == ["dopo"])
        #expect(exported.comments.contains("X_CUSTOM=keep=me"))
        #expect(try Data(contentsOf: source) == Data(bytes))
    }

    /// Private data that gzip shrinks to almost nothing but that would push the manifest past the payload limit is
    /// refused as too long, not with a codec error, and nothing is written.
    @Test func privateDataTooLargeUncompressedIsTooLong() throws {
        let directory = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.opus")
        try Data(try PortableFixtures.silence()).write(to: source)
        let notes = JSON.object(JSONObject([("example.com", .string(String(repeating: "a", count: ZirmetoPayload.maxRaw - 1024)))]))
        let stale = ZirmetoDocument(state: .staleAudio, manifest: JSONObject([("x", notes)]))
        var note = Note(title: "Note")
        note.transcript = [TranscriptSegment(text: "dopo", start: 0, end: 0.5, speakerID: "S1")]
        let output = directory.appendingPathComponent("export.opus")

        #expect(throws: PortableExportError.tooLong) {
            try PortableTranscript.export(note: note, opus: source, destination: output, unassignedLabel: "Unknown speaker", source: stale)
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    @Test func aVerifiedSourceKeepsItsPrivateDataAndVariants() throws {
        let directory = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("doc.opus")
        try Data(try PortableFixtures.documentWithPrivateData([Word("S1", 0, 500, "hello")], title: "Old")).write(to: source)
        let before = ZirmetoDocument.read(source)
        try #require(before.state == .ok)
        var note = Note(title: "Old")
        note.transcript = [TranscriptSegment(text: "hello", start: 0, end: 0.5, speakerID: "S1")]
        let output = directory.appendingPathComponent("out.opus")

        try PortableTranscript.export(note: note, opus: source, destination: output, unassignedLabel: "Unknown speaker")

        let exported = ZirmetoDocument.read(output)
        #expect(exported.state == .ok)
        #expect(exported.manifest?["x"]?.serialized() == before.manifest?["x"]?.serialized())
        #expect(exported.variants.prefix(2).map(\.id) == before.variants.map(\.id))
        #expect(exported.variants.prefix(2).map(\.body) == before.variants.map(\.body))
    }

    /// D56 and D47: every write keeps a speaker's members verbatim, `voiceSource` and members this app does not know
    /// included; only `label` and approved optional colour/naming hints change. iOS diarizes as `spk_N`, so a new
    /// variant adds its own speakers and never
    /// stamps or re-ranks a desktop `<group>~n` voice. The `x["codemyriad.io"]` mirror stays byte for byte.
    @Test func everyWriteKeepsTheSpeakersUnknownMembers() throws {
        let directory = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let stamp = #"{"inputSHA256":"\#(String(repeating: "a", count: 64))","turnsSHA256":"\#(String(repeating: "b", count: 64))"}"#
        let first = try PortableFixtures.document([Word("others~2", 0, 500, "hello")], title: "Desktop")
        var base = ZirmetoDocument.read(first)
        base.manifest?["speakers"] = .array([.object(try JSON.parseObject(
            #"{"id":"others~2","label":"Speaker 2","voiceSource":\#(stamp),"futureMember":{"n":9007199254740993}}"#))])
        base.manifest?["x"] = .object(try JSON.parseObject(
            #"{"codemyriad.io":{"meeting":{"speakers":[{"id":"others~2","voiceSource":\#(stamp)}]}}}"#))
        let source = directory.appendingPathComponent("doc.opus")
        try Data(try ZirmetoDocument.create(first, transcript: Transcript([Word("others~2", 0, 500, "hello")], language: "it"),
                                            title: "Desktop", processing: JSONObject(), existing: base)).write(to: source)
        let before = ZirmetoDocument.read(source)
        try #require(before.state == .ok)
        let original = try #require(before.manifest?["speakers"]?.array?.first?.object)
        func withLabel(_ label: String, withHints: Bool = false) -> JSONObject {
            var speaker = original
            speaker["label"] = .string(label)
            if withHints {
                speaker["colourIndex"] = .int(0)
                speaker["provenance"] = .string("user")
            }
            return speaker
        }

        // An export with a rename and a variant diarized on this device.
        var note = Note(title: "Desktop")
        note.transcript = [TranscriptSegment(text: "hello", start: 0, end: 0.5, speakerID: "others~2"),
                           TranscriptSegment(text: "hello", start: 0.5, end: 1, speakerID: "spk_1")]
        note.speakers = [NoteSpeaker(id: "others~2", name: "Mira"), NoteSpeaker(id: "spk_1", name: "Speaker 1")]
        let output = directory.appendingPathComponent("out.opus")
        try PortableTranscript.export(note: note, opus: source, destination: output, unassignedLabel: "Unknown speaker")
        let exported = ZirmetoDocument.read(output)
        #expect(exported.state == .ok)
        let speakers = exported.manifest?["speakers"]?.array?.compactMap { $0.object }
        #expect(speakers == [withLabel("Mira", withHints: true), try JSON.parseObject(#"{"id":"spk_1","label":"Speaker 1","colourIndex":1,"provenance":"unnamed"}"#)])
        #expect(exported.manifest?["x"]?.serialized() == before.manifest?["x"]?.serialized())

        // A rename in place.
        let renamed = directory.appendingPathComponent("renamed.opus")
        try ZirmetoDocument.relabel(source, existing: before, labels: ["others~2": "Ada"], target: renamed)
        let relabelled = ZirmetoDocument.read(renamed)
        var renamedSpeaker = withLabel("Ada")
        renamedSpeaker["provenance"] = .string("user")
        #expect(relabelled.manifest?["speakers"]?.array?.compactMap { $0.object } == [renamedSpeaker])
        #expect(relabelled.manifest?["x"]?.serialized() == before.manifest?["x"]?.serialized())
    }

    /// D47 and parity report risk 4: a passage without a speaker is the speaker `unassigned`, labelled as the app shows
    /// such passages in the user's language, never with its raw id, which Android and this app's reader take for an
    /// unlabelled speaker ("Speaker N"). The entry exists only when a word uses it.
    @Test func aPassageWithoutASpeakerIsLabelledAsTheAppShowsIt() throws {
        let directory = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("audio.opus")
        try Data(try PortableFixtures.silence()).write(to: source)
        var note = Note(title: "Meeting")
        note.speakers = [NoteSpeaker(id: "spk_1", name: "Ada")]
        note.transcript = [TranscriptSegment(text: "hello", start: 0, end: 0.4, speakerID: "spk_1"),
                           TranscriptSegment(text: "chi parla?", start: 0.4, end: 0.9)]
        let output = directory.appendingPathComponent("out.opus")

        try PortableTranscript.export(note: note, opus: source, destination: output, unassignedLabel: "Voce sconosciuta")

        let exported = ZirmetoDocument.read(output)
        #expect(exported.state == .ok)
        #expect(exported.manifest?["speakers"]?.array?.compactMap { $0.object }
                == [try JSON.parseObject(#"{"id":"spk_1","label":"Ada","colourIndex":0,"provenance":"user"}"#),
                    try JSON.parseObject(#"{"id":"unassigned","label":"Voce sconosciuta"}"#)])
        #expect(exported.selected()?.transcript?.words.map(\.speaker) == ["spk_1", "unassigned", "unassigned"])
        // Every reader, this one included, shows the label as stored.
        let reread = try #require(PortableTranscript.read(from: output))
        var imported = Note(title: "Riunione")
        imported.transcript = reread.segments; imported.speakers = reread.speakers
        #expect(NoteTranscripts.sealed(imported).turns.map(\.name) == [.named("Ada"), .named("Voce sconosciuta")])

        // Without such a passage there is no entry.
        note.transcript[1].speakerID = "spk_1"
        let named = directory.appendingPathComponent("named.opus")
        try PortableTranscript.export(note: note, opus: source, destination: named, unassignedLabel: "Voce sconosciuta")
        #expect(ZirmetoDocument.read(named).manifest?["speakers"]?.array?.compactMap { $0.object?["id"]?.string } == ["spk_1"])
    }

    /// A verified source that has an `unassigned` entry already keeps it verbatim, its label too: the label was written
    /// when its words were produced (D47), and an export in another language must not rewrite it. The note's name for
    /// `unassigned`, read from that entry, changes the label only once the user renames it, as for any speaker.
    @Test func aVerifiedSourcesUnassignedEntryKeepsItsStoredLabel() throws {
        let directory = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try PortableFixtures.document([Word("unassigned", 0, 400, "hello")], title: "Shared",
                                                  labels: ["unassigned": "Unknown speaker"])
        var base = ZirmetoDocument.read(first)
        base.manifest?["speakers"] = .array([.object(try JSON.parseObject(#"{"id":"unassigned","label":"Unknown speaker","futureMember":1}"#))])
        let source = directory.appendingPathComponent("doc.opus")
        try Data(try ZirmetoDocument.create(first, transcript: Transcript([Word("unassigned", 0, 400, "hello")], language: "en"),
                                            title: "Shared", processing: JSONObject(), existing: base)).write(to: source)
        let portable = try #require(PortableTranscript.read(from: source))
        try #require(portable.state == .ok)
        let entry = try JSON.parseObject(#"{"id":"unassigned","label":"Unknown speaker","futureMember":1}"#)

        // An Italian export that adds a passage without a speaker, and one where the shown version names no one.
        var note = Note(title: "Shared")
        note.transcript = portable.segments + [TranscriptSegment(text: "hello", start: 0.4, end: 0.8)]
        note.speakers = portable.speakers
        var nobody = Note(title: "Shared")
        nobody.transcript = [TranscriptSegment(text: "hello", start: 0, end: 0.8)]
        for (index, exporting) in [note, nobody].enumerated() {
            let output = directory.appendingPathComponent("out-\(index).opus")
            try PortableTranscript.export(note: exporting, opus: source, destination: output, unassignedLabel: "Voce sconosciuta")
            let exported = ZirmetoDocument.read(output)
            #expect(exported.state == .ok)
            var expected = entry
            if index == 0 {
                expected["colourIndex"] = .int(0)
                expected["provenance"] = .string("source")
            }
            #expect(exported.manifest?["speakers"]?.array?.compactMap { $0.object } == [expected], "export \(index)")
        }

        note.renameSpeaker("unassigned", name: "Mira")
        let renamed = directory.appendingPathComponent("renamed.opus")
        try PortableTranscript.export(note: note, opus: source, destination: renamed, unassignedLabel: "Voce sconosciuta")
        #expect(ZirmetoDocument.read(renamed).manifest?["speakers"]?.array?.compactMap { $0.object }
                == [try JSON.parseObject(#"{"id":"unassigned","label":"Mira","futureMember":1,"colourIndex":0,"provenance":"user"}"#)])
    }
}

@Suite struct ImportedOnlyTests {
    private func imported(_ text: String) -> TranscriptVersion {
        var version = TranscriptVersion(kind: .imported, segments: [TranscriptSegment(text: text, start: 0, end: 1, speakerID: "S1")],
                                        speakers: [NoteSpeaker(id: "S1", name: "Ada")])
        version.portableID = "words"
        return version
    }

    private func note(showing version: TranscriptVersion, versions: [TranscriptVersion]) -> Note {
        var note = Note(title: "Imported")
        note.versions = versions
        note.selectedVersionID = version.id
        note.transcript = version.segments
        note.speakers = version.speakers
        return note
    }

    @Test func aNoteShowingAnImportedVersionAsReadHoldsOnlyImportedVersions() {
        let first = imported("first"), second = imported("second")
        let note = note(showing: first, versions: [first, second])
        #expect(note.showsImportedVersion)
        #expect(note.holdsOnlyImportedVersions)
    }

    @Test func anEditOrALocalVersionIsSomethingMadeHere() {
        let first = imported("first")
        var edited = note(showing: first, versions: [first])
        edited.transcript[0].text = "edited"
        #expect(!edited.showsImportedVersion)
        #expect(!edited.holdsOnlyImportedVersions)

        let local = TranscriptVersion(kind: .transcription, segments: [TranscriptSegment(text: "nuova", start: 0, end: 1)], speakers: [])
        let withLocal = note(showing: first, versions: [first, local])
        #expect(withLocal.showsImportedVersion)
        #expect(!withLocal.holdsOnlyImportedVersions)

        let empty = TranscriptVersion(kind: .previous, segments: [], speakers: [])
        #expect(note(showing: first, versions: [first, empty]).holdsOnlyImportedVersions)
        #expect(!note(showing: local, versions: [first, local]).showsImportedVersion)
    }
}

@Suite struct ImportedNoteTests {
    private let audio = ImportedAudio(filename: "source.m4a", duration: 12, waveform: [0.5])

    /// A plain import has no words, so no language: never the Settings one (D53.2).
    @Test func aPlainImportIsTitledByItsNameAndWaitsForATranscript() {
        let id = UUID(), date = Date(timeIntervalSince1970: 1_000)
        let note = ImportedNote.make(id: id, displayName: "memo.m4a", fallbackTitle: "Imported audio", sha256: "abc",
                                     importedAt: date, audio: audio)
        #expect(note.id == id)
        #expect(note.title == "memo")
        #expect(note.createdAt == date)
        #expect(note.origin == .imported)
        #expect(note.sourceSha256 == "abc")
        #expect(note.status == .audioOnly)
        #expect(note.language == "")
        #expect(note.document == nil)
        #expect(ImportedNote.wantsTranscription(note))
    }

    @Test func aDocumentBringsItsTitleDateDurationAndTranscript() throws {
        let bytes = try PortableFixtures.document([Word("S1", 0, 500, "hello")], title: "  Council session ")
        let portable = try #require(PortableTranscript(ZirmetoDocument.read(bytes)))
        let note = ImportedNote.make(id: UUID(), displayName: "export.opus", fallbackTitle: "Imported audio", sha256: "s",
                                     importedAt: Date(timeIntervalSince1970: 0), audio: audio, document: portable)
        #expect(note.title == "Council session")
        #expect(note.createdAt == portable.createdAt)
        #expect(note.duration == 1)
        #expect(note.origin == .importedDocument)
        #expect(note.status == .ready)
        #expect(note.language == "it")
        #expect(note.document?.state == .ok)
        #expect(note.text == "hello")
        #expect(!ImportedNote.wantsTranscription(note))
    }

    @Test func aNewerFormatIsNeverTranscribedOnItsOwn() throws {
        let bytes = try PortableFixtures.document([Word("S1", 0, 500, "hello")], title: "T")
        let newer = try PortableFixtures.rewritingComments(bytes) {
            $0.hasPrefix("CASSINI_FORMAT=") ? "CASSINI_FORMAT=org.cassini.portable-meeting/99" : $0
        }
        let portable = try #require(PortableTranscript(ZirmetoDocument.read(newer)))
        let note = ImportedNote.make(id: UUID(), displayName: "x.opus", fallbackTitle: "F", sha256: "s", importedAt: Date(),
                                     audio: audio, document: portable)
        #expect(note.document?.state == .unknownFormat)
        #expect(note.title == "x")
        #expect(note.transcript.isEmpty)
        #expect(!ImportedNote.wantsTranscription(note))
    }

    @Test func unplayableAudioIsNotQueued() {
        var note = Note(title: "x")
        note.audio = .unplayable(.unsupportedFormat)
        #expect(!ImportedNote.wantsTranscription(note))
    }
}

@Suite struct DocumentTrustTests {
    @Test func trustFollowsTheDocumentState() {
        #expect(DocumentTrust(.ok) == .verified)
        #expect(DocumentTrust(.unverified) == .notVerified)
        #expect(DocumentTrust(.plainAudio) == .notVerified)
        #expect(DocumentTrust(.staleAudio) == .audioChanged)
        #expect(DocumentTrust(.unreadable) == .unreadable)
        #expect(DocumentTrust(.invalidMetadata) == .unreadable)
        #expect(DocumentTrust(.unknownFormat) == .newerFormat)
        #expect(DocumentTrust.of(Note(title: "plain")) == nil)
    }

    @Test func notVerifiedStopsShowingItsBannerAfterPlayAnyway() {
        #expect(!DocumentTrust.showsBanner(DocumentInfo(state: .ok)))
        #expect(DocumentTrust.showsBanner(DocumentInfo(state: .unverified)))
        #expect(!DocumentTrust.showsBanner(DocumentInfo(state: .unverified, trustAcknowledged: true)))
        #expect(DocumentTrust.showsBanner(DocumentInfo(state: .staleAudio, trustAcknowledged: true)))
        for state in [DocumentState.staleAudio, .unreadable, .invalidMetadata, .unknownFormat] {
            #expect(DocumentTrust.showsBanner(DocumentInfo(state: state)))
        }
        #expect(DocumentTrust.allCases.filter(\.offersPlayAnyway) == [.notVerified])
    }

    // ports: NoteViewModelTest#theTrustChipTogglesTheBannerAndPlayAnywayAcknowledges
    @Test func theTrustChipTogglesTheBannerAndPlayAnywayAcknowledges() {
        // The chip shows a verified note's banner and hides it again.
        let verified = DocumentInfo(state: .ok)
        #expect(!DocumentTrust.showsBanner(verified, toggled: false))
        #expect(DocumentTrust.showsBanner(verified, toggled: true))
        // Not verified shows the banner, with Play anyway, which acknowledges it; the chip brings it back.
        var unverified = DocumentInfo(state: .unverified)
        #expect(DocumentTrust.showsBanner(unverified))
        #expect(DocumentTrust(unverified.state).offersPlayAnyway)
        unverified.trustAcknowledged = true
        #expect(!DocumentTrust.showsBanner(unverified))
        #expect(DocumentTrust.showsBanner(unverified, toggled: true))
        // The chip hides a banner shown by default.
        #expect(!DocumentTrust.showsBanner(DocumentInfo(state: .staleAudio), toggled: true))
    }
}

@Suite struct PortableMarkedMomentsTests {
    private static func resource(_ name: String) throws -> URL {
        let file = name as NSString
        return try #require(
            Bundle.module.url(forResource: file.deletingPathExtension, withExtension: file.pathExtension, subdirectory: "marked-moments"),
            "Missing Resources/marked-moments/\(name)"
        )
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @Test func vendoredMarkedMomentsVectorsMatchUpstreamPin() throws {
        let pinData = try Data(contentsOf: try Self.resource("UPSTREAM.json"))
        let pin = try JSON.parseObject(String(decoding: pinData, as: UTF8.self))
        let files = try #require(pin["files"]?.object)
        #expect(files.keys.sorted() == [
            "mark-moment.json",
            "marked-moments-passthrough.expected.json",
            "marked-moments-passthrough.opus",
            "marked-moments.expected.json",
            "marked-moments.md",
            "marked-moments.opus",
        ])
        for name in files.keys {
            let expectedHash = try #require(files[name]?.object?["sha256"]?.string)
            let data = try Data(contentsOf: try Self.resource(name))
            #expect(Self.sha256(data) == expectedHash, "SHA-256 drift for \(name)")
        }
    }

    @Test func markedMomentsOpusVectorRoundTripsAndPreservesLegacyNotes() throws {
        let vectorURL = try Self.resource("marked-moments.opus")
        let expectedData = try Data(contentsOf: try Self.resource("marked-moments.expected.json"))
        let expected = try JSON.parseObject(String(decoding: expectedData, as: UTF8.self))
        let expectedMoments = try #require(expected["rebuiltMeetingJson"]?.object?["moments"]?.array)
        let expectedLegacyNotes = try #require(expected["legacyNotesUntouched"]?.array)

        let portable = try #require(PortableTranscript.read(from: vectorURL))
        #expect(portable.state == .ok)
        #expect(portable.moments.count == 3)
        #expect(portable.moments.map(\.atMs) == [0, 4500, 14000])
        #expect(portable.moments.map(\.resolvedPortableID) == [
            "10000000-0000-4000-8000-000000000001",
            "10000000-0000-4000-8000-000000000002",
            "10000000-0000-4000-8000-000000000003",
        ])
        #expect(portable.moments.map(\.label) == ["Kickoff", nil, "Action item"])

        var note = ImportedNote.make(
            id: UUID(), displayName: "marked-moments.opus", fallbackTitle: "Fallback",
            sha256: "test", importedAt: Date(timeIntervalSince1970: 1_796_724_000),
            audio: ImportedAudio(filename: "playback.caf", originalFilename: "marked-moments.opus", duration: 20),
            document: portable
        )
        #expect(note.bookmarks == portable.moments)
        #expect(ArchiveContents.matchesImportedDocument(note, portable))

        let directory = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let exportedURL = directory.appendingPathComponent("roundtrip.opus")
        try PortableTranscript.export(note: note, opus: vectorURL, destination: exportedURL, unassignedLabel: "Unknown speaker", allowEmpty: true)

        let exportedDoc = ZirmetoDocument.read(exportedURL)
        #expect(exportedDoc.state == .ok)
        let cm = try #require(exportedDoc.manifest?["x"]?.object?["codemyriad.io"]?.object)
        let writtenMoments = try #require(cm["meeting"]?.object?["moments"]?.array)
        #expect(writtenMoments == expectedMoments)
        #expect(cm["passthrough"] == nil, "D116 writers never place moments in passthrough")
        let legacyNotes = try #require(exportedDoc.manifest?["x"]?.object?["gocassini.com"]?.object?["notes"]?.array)
        #expect(legacyNotes == expectedLegacyNotes, "Legacy gocassini.com notes stay untouched")

        // Re-reading the exported file reproduces the same moments.
        let reimported = try #require(PortableTranscript.read(from: exportedURL))
        #expect(reimported.moments == portable.moments)

        // Modifying bookmarks invalidates clean-archive match; clearing bookmarks omits moments (never writes []).
        note.removeBookmark(note.bookmarks[1].id)
        #expect(!ArchiveContents.matchesImportedDocument(note, portable))
        note.bookmarks = []
        let clearedURL = directory.appendingPathComponent("cleared.opus")
        try PortableTranscript.export(note: note, opus: vectorURL, destination: clearedURL, unassignedLabel: "Unknown speaker", allowEmpty: true)
        let clearedDoc = ZirmetoDocument.read(clearedURL)
        #expect(clearedDoc.manifest?["x"]?.object?["codemyriad.io"]?.object?["meeting"]?.object?["moments"] == nil)
        #expect(clearedDoc.manifest?["x"]?.object?["gocassini.com"]?.object?["notes"]?.array == expectedLegacyNotes)
    }

    @Test func markedMomentsPassthroughVectorMigratesToMeetingMomentsOnWrite() throws {
        let vectorURL = try Self.resource("marked-moments-passthrough.opus")
        let portable = try #require(PortableTranscript.read(from: vectorURL))
        #expect(portable.state == .ok)
        #expect(portable.moments.count == 3)
        #expect(portable.moments.map(\.atMs) == [1200, 6000, 12000])
        #expect(portable.moments[0].portableID == nil, "Missing id accepted on read")
        #expect(portable.moments[1].portableID == "10000000-0000-4000-8000-000000000010")
        #expect(portable.moments[1].label == nil, "Legacy 'Marked moment' placeholder stripped")
        #expect(portable.moments[2].label == "Follow-up")

        let note = ImportedNote.make(
            id: UUID(), displayName: "marked-moments-passthrough.opus", fallbackTitle: "Fallback",
            sha256: "test", importedAt: Date(timeIntervalSince1970: 1_796_727_600),
            audio: ImportedAudio(filename: "playback.caf", originalFilename: "marked-moments-passthrough.opus", duration: 20),
            document: portable
        )
        let directory = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let migratedURL = directory.appendingPathComponent("migrated.opus")
        try PortableTranscript.export(note: note, opus: vectorURL, destination: migratedURL, unassignedLabel: "Unknown speaker", allowEmpty: true)

        let migratedDoc = ZirmetoDocument.read(migratedURL)
        #expect(migratedDoc.state == .ok)
        let cm = try #require(migratedDoc.manifest?["x"]?.object?["codemyriad.io"]?.object)
        let moments = try #require(cm["meeting"]?.object?["moments"]?.array)
        #expect(moments.count == 3)

        let first = try #require(moments[0].object)
        let assignedID = try #require(first["id"]?.string)
        #expect(!assignedID.isEmpty && UUID(uuidString: assignedID) != nil, "Missing id assigned a UUID on write")
        #expect(first["atMs"] == .int(1200))
        #expect(first["label"] == nil)
        #expect(first["futureMeta"]?.object?["origin"] == .string("legacy-ios"))

        let second = try #require(moments[1].object)
        #expect(second["id"] == .string("10000000-0000-4000-8000-000000000010"))
        #expect(second["atMs"] == .int(6000))
        #expect(second["label"] == nil, "Legacy placeholder never re-emitted")

        let third = try #require(moments[2].object)
        #expect(third["id"] == .string("10000000-0000-4000-8000-000000000011"))
        #expect(third["atMs"] == .int(12000))
        #expect(third["label"] == .string("Follow-up"))

        let passthrough = try #require(cm["passthrough"]?.object)
        #expect(passthrough["moments"] == nil, "passthrough.moments removed after migration")
        #expect(passthrough["legacyAppKey"] == .int(42), "Other passthrough keys preserved")
    }

    @Test func freshExportWritesMomentsWhenPresentAndOmitsXWhenAbsent() throws {
        let directory = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("audio.opus")
        try Data(try PortableFixtures.silence()).write(to: source)

        var emptyNote = Note(title: "No moments")
        emptyNote.duration = 20
        emptyNote.transcript = [TranscriptSegment(text: "Hello", start: 0, end: 1)]
        let emptyOut = directory.appendingPathComponent("empty.opus")
        try PortableTranscript.export(note: emptyNote, opus: source, destination: emptyOut, unassignedLabel: "Unknown speaker")
        #expect(ZirmetoDocument.read(emptyOut).manifest?["x"] == nil, "Absence stays absent")

        var markedNote = emptyNote
        let firstID = UUID(), secondID = UUID()
        markedNote.addBookmark(at: 14.5, id: secondID)
        markedNote.addBookmark(at: 4.0, id: firstID)
        let markedOut = directory.appendingPathComponent("marked.opus")
        try PortableTranscript.export(note: markedNote, opus: source, destination: markedOut, unassignedLabel: "Unknown speaker")

        let doc = ZirmetoDocument.read(markedOut)
        let moments = try #require(doc.manifest?["x"]?.object?["codemyriad.io"]?.object?["meeting"]?.object?["moments"]?.array)
        #expect(moments.count == 2)
        #expect(moments[0].object?["id"] == .string(firstID.uuidString.lowercased()))
        #expect(moments[0].object?["atMs"] == .int(4000))
        #expect(moments[0].object?["label"] == nil)
        #expect(moments[1].object?["id"] == .string(secondID.uuidString.lowercased()))
        #expect(moments[1].object?["atMs"] == .int(14500))
        #expect(moments[1].object?["label"] == nil)

        let roundTripped = try #require(PortableTranscript.read(from: markedOut))
        #expect(roundTripped.moments.map(\.id) == [firstID, secondID])
        #expect(roundTripped.moments.map(\.atMs) == [4000, 14500])
    }

    @Test func markMomentBehaviourVectorMatchesContract() throws {
        let data = try Data(contentsOf: try Self.resource("mark-moment.json"))
        let root = try JSON.parseObject(String(decoding: data, as: UTF8.self))

        for entry in try #require(root["markCases"]?.array) {
            let item = try #require(entry.object)
            let name = try #require(item["name"]?.string)
            var note = Note(title: name); note.duration = 60
            for existing in try #require(item["existing"]?.array) {
                let obj = try #require(existing.object)
                let idStr = try #require(obj["id"]?.string)
                let atMs = try obj.number("atMs")
                note.bookmarks.append(Bookmark(id: try #require(UUID(uuidString: idStr)), atMs: atMs, portableID: idStr))
            }
            let insert = try #require(item["insert"]?.object)
            let insertID = try #require(insert["id"]?.string)
            let insertAtMs = try insert.number("atMs")
            let added = note.addBookmark(atMs: insertAtMs, id: try #require(UUID(uuidString: insertID)), portableID: insertID)
            #expect(added == (item["expectedAdded"]?.bool == true), "\(name)")
            let expected = try #require(item["expectedMoments"]?.array)
            #expect(note.bookmarks.map(\.resolvedPortableID) == expected.compactMap { $0.object?["id"]?.string }, "\(name)")
            #expect(note.bookmarks.map(\.atMs) == (try expected.map { try #require($0.object).number("atMs") }), "\(name)")
        }

        for entry in try #require(root["readerNormalizationCases"]?.array) {
            let item = try #require(entry.object)
            let name = try #require(item["name"]?.string)
            let input = try #require(item["input"]?.object)
            let expectedLabel = item["expectedLabel"]?.string
            #expect(Bookmark.normalizedLabel(input["label"]?.string) == expectedLabel, "\(name)")
            let hasID = input["id"]?.string?.isEmpty == false
            #expect((!hasID) == (item["requiresIdAssignmentOnWrite"]?.bool == true), "\(name)")
        }

        for entry in try #require(root["removeCases"]?.array) {
            let item = try #require(entry.object)
            let name = try #require(item["name"]?.string)
            var note = Note(title: name); note.duration = 60
            for existing in try #require(item["existing"]?.array) {
                let obj = try #require(existing.object)
                let idStr = try #require(obj["id"]?.string)
                let atMs = try obj.number("atMs")
                note.bookmarks.append(Bookmark(id: try #require(UUID(uuidString: idStr)), atMs: atMs, portableID: idStr))
            }
            let removeIDString = try #require(item["removeId"]?.string)
            let removeID = try #require(UUID(uuidString: removeIDString))
            note.removeBookmark(removeID)
            let expected = try #require(item["expectedMoments"]?.array)
            #expect(note.bookmarks.map(\.resolvedPortableID) == expected.compactMap { $0.object?["id"]?.string }, "\(name)")
        }
    }

    @Test func markedMomentsVectorMarkdownExcludesMomentsAndMatchesGolden() throws {
        let vectorURL = try Self.resource("marked-moments.opus")
        let golden = try String(contentsOf: try Self.resource("marked-moments.md"), encoding: .utf8)
        let doc = ZirmetoDocument.read(vectorURL)
        let portable = try #require(PortableTranscript(doc))
        var note = ImportedNote.make(
            id: UUID(), displayName: "marked-moments.opus", fallbackTitle: "Fallback",
            sha256: "test", importedAt: Date(timeIntervalSince1970: 1_796_724_000),
            audio: ImportedAudio(filename: "playback.caf", originalFilename: "marked-moments.opus", duration: 20),
            document: portable
        )
        // Desktop round-trip vectors store words in a sidecar transcript; populate the matching turns.
        note.speakers = [
            NoteSpeaker(id: "spk-1", name: "Sam", colourIndex: 0, provenance: .user),
            NoteSpeaker(id: "spk-2", name: "Robin", colourIndex: 1, provenance: .user),
        ]
        note.transcript = [
            TranscriptSegment(text: "Welcome to the design review.", start: 0, end: 3, speakerID: "spk-1"),
            TranscriptSegment(text: "Marked moments travel in the Opus file.", start: 4, end: 8, speakerID: "spk-2"),
            TranscriptSegment(text: "Let us ship the contract first.", start: 14, end: 17, speakerID: "spk-1"),
        ]
        let copy = MarkdownCopy(speakersLine: "Speakers: {names}", transcriptHeading: "Transcript",
                                notesHeading: "Notes", overLine: "(over {names})",
                                speakerList: { $0.joined(separator: ", ") })
        let transcript = ExportTranscript(note: note, unassignedLabel: "Unknown speaker")
        let rendered = MarkdownExport.write(
            transcript,
            dateLine: "Tuesday 8 December 2026, 10:00 · under 1 min",
            copy: copy,
            notes: MarkdownExport.notes(in: doc.manifest)
        )
        #expect(rendered.trimmingCharacters(in: .newlines) == golden.trimmingCharacters(in: .newlines))
        for excluded in ["Kickoff", "Action item", "futureMeta"] {
            #expect(!rendered.contains(excluded), "Marked moments must not appear in Markdown export: \(excluded)")
        }
        #expect(rendered.contains("Legacy note stays in gocassini.com"))
    }

    @Test func malformedAndOutOfRangePortableTimestampsAreRejectedWithoutCrashing() throws {
        let directory = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let rawMoments: [JSONObject] = [
            JSONObject([("id", .string("m-int64max")), ("atMs", .number("9223372036854775807"))]),
            JSONObject([("id", .string("m-over-max")), ("atMs", .number("9007199254740992"))]),
            JSONObject([("id", .string("m-overflow")), ("atMs", .number("99999999999999999999999"))]),
            JSONObject([("id", .string("m-negative")), ("atMs", .number("-500"))]),
            JSONObject([("id", .string("m-float")), ("atMs", .number("12.5"))]),
            JSONObject([("id", .string("m-string")), ("atMs", .string("5000"))]),
            JSONObject([("id", .string("m-max-valid")), ("atMs", .number("9007199254740991"))]),
            JSONObject([("id", .string("m-normal")), ("atMs", .number("2500")), ("label", .string("Valid"))]),
        ]
        let malformedBytes = try ZirmetoDocument.create(
            PortableFixtures.silence(),
            transcript: Transcript([Word("a", 0, 1000, "Hello")], language: "en"),
            title: "Malformed moments",
            processing: JSONObject(),
            moments: rawMoments
        )
        let malformedURL = directory.appendingPathComponent("malformed-moments.opus")
        try Data(malformedBytes).write(to: malformedURL)

        let portable = try #require(PortableTranscript.read(from: malformedURL))
        #expect(portable.state == .ok)
        #expect(portable.moments.map(\.portableID) == ["m-normal", "m-max-valid"])
        #expect(portable.moments[0].atMs == 2500)
        #expect(portable.moments[0].label == "Valid")
        #expect(portable.moments[1].atMs > 0 && portable.moments[1].atMs <= Bookmark.maxAtMs)

        // Checked conversions on Bookmark never trap on non-finite or overflow values.
        #expect(Bookmark(time: .infinity).atMs == 0)
        #expect(Bookmark(time: .nan).atMs == 0)
        #expect(Bookmark(time: -42).atMs == 0)
        #expect(Bookmark(time: 1e30).atMs == Bookmark.maxAtMs)
        #expect(Bookmark(atMs: .max).atMs <= Bookmark.maxAtMs)
        #expect(Bookmark(atMs: -10).atMs == 0)
    }
}
