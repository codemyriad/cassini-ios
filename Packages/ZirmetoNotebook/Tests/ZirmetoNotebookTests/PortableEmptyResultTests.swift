import Foundation
import Testing
import ZirmetoCore
@testable import ZirmetoNotebook

struct PortableEmptyResultTests {
    private let start = "2026-11-23T14:36:00+01:00"

    private func result(_ style: TranscriptStyle) -> Note {
        var note = Note(title: "Quiet", createdAt: Date(timeIntervalSince1970: 1_798_000_000))
        note.status = .ready
        note.language = "und"
        var version = TranscriptVersion(kind: .transcription, segments: [], speakers: [], language: note.language)
        version.writingDown = .init(transcriptStyle: style)
        note.versions = [version]
        note.selectVersion(version.id)
        return note
    }

    private func export(_ note: Note, _ source: URL, to destination: URL) throws -> ZirmetoDocument {
        try PortableTranscript.export(note: note, opus: source, destination: destination,
                                      unassignedLabel: "Unknown", allowEmpty: true)
        let doc = ZirmetoDocument.read(destination)
        #expect(doc.state == .ok)
        return doc
    }

    @Test func aBookmarkOrUserStartPreservesARecordedEmptyResult() throws {
        let dir = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("source.opus")
        try Data(PortableFixtures.silence()).write(to: source)
        for style in TranscriptStyle.allCases {
            var note = result(style)
            if style == .clean { note.bookmarks = [Bookmark(atMs: 200, label: "Quiet")] }
            else { note.origin = .recovered; note.userStartedAt = start }
            let doc = try export(note, source, to: dir.appendingPathComponent(style.rawValue + ".opus"))
            let saved = try #require(PortableTranscript(doc))
            #expect(saved.selected?.writingDown?.transcriptStyle == style)
            #expect(saved.userStartedAt == note.userStartedAt)
            #expect(saved.moments.map(\.resolvedPortableID) == note.bookmarks.map(\.resolvedPortableID))
            let x = try #require(doc.manifest?["x"]?.object)
            let domain = try x.object("codemyriad.io")
            #expect(domain["schema"] == .int(1))
            #expect(domain["sessionId"] == .string(note.id.uuidString))
            #expect(domain["origin"] == .string("Recording"))
            let meeting = try domain.object("meeting")
            #expect(meeting["transcript"]?.object?["status"] == .string("done"))
            #expect(meeting["recordingDetails"] == nil)
            #expect(x["gocassini.com"]?.object?["transcriptStylePayloads"]?.object?[doc.defaultId ?? ""] != nil)
        }
    }

    /// Simulate a verified document from another writer, keeping the previous style and body digest in place.
    private func original(_ library: JSON, in dir: URL) throws -> URL {
        let initial = dir.appendingPathComponent("initial.opus")
        let source = dir.appendingPathComponent("original.opus")
        let bytes = try ZirmetoDocument.create(PortableFixtures.silence(), transcript: Transcript([], language: "und"),
                                               title: "Test", processing: JSONObject(), transcriptStyle: .clean)
        try Data(bytes).write(to: initial)
        var doc = ZirmetoDocument.read(bytes)
        var x = try #require(doc.manifest?["x"]?.object)
        x["codemyriad.io"] = library
        x["other.example"] = .number("9007199254740993")
        doc.manifest?["x"] = .object(x)
        try ZirmetoDocument.retitle(initial, existing: doc, title: "Earlier", target: source)
        return source
    }

    private func emptyLibrary() throws -> JSONObject {
        try JSON.parseObject("""
            {"schema":1,"sessionId":"461cd52d-abe7-4e16-b90d-523992da283e","origin":"Recording",
             "revision":7,"namePrefix":"2026-11-23--14.36-","meeting":{"version":1,"title":"Earlier",
             "titleSource":"user","speakers":[],"transcript":{"status":"failed","reference":null,"extra":42},
             "etaMinutes":null,"error":null,"quoteOverride":null,"received":null}}
            """)
    }

    private func emptyPair(at source: URL, status: String, native: Bool) throws -> (ZirmetoDocument, Note) {
        let raw = source.deletingLastPathComponent().appendingPathComponent("raw.opus")
        let body = Transcript([], language: "und")
        let first = try ZirmetoDocument.create(PortableFixtures.silence(), transcript: body, title: "Test",
                                               processing: JSONObject(), transcriptStyle: .verbatim)
        let second = try ZirmetoDocument.create(first, transcript: body, title: "Test", processing: JSONObject(),
                                                existing: ZirmetoDocument.read(first), transcriptStyle: .clean)
        try Data(second).write(to: raw)
        var doc = ZirmetoDocument.read(second)
        let oldDefault = try #require(doc.defaultId)
        let alternate = try #require(doc.variants.first?.id)
        let claims = try #require(doc.manifest?["x"]?.object?["gocassini.com"]?.object)
        var bindings = try claims.object("transcriptStylePayloads")
        let hash = try #require(bindings[alternate])
        #expect(bindings[oldDefault] == hash)
        // A bad alternate digest must never be repaired just because the words match.
        if status == "queued" { bindings[alternate] = .string(String(repeating: "0", count: 64)) }
        var library = try emptyLibrary()
        var meeting = try library.object("meeting")
        var state = try meeting.object("transcript")
        state["status"] = status == "missing" ? nil : .string(status)
        meeting["transcript"] = .object(state)
        var writing = try JSON.parseObject("""
            {"wallDurationMs":1200,"resumed":false,"future":9007199254740993,
             "speakerSeparation":{"status":"skipped","reason":"unavailable"}}
            """)
        writing["transcriptId"] = .string(oldDefault)
        writing["transcriptStyle"] = .string("clean")
        var shared = JSONObject()
        let details = JSON.object(JSONObject([("writingDown", .object(writing))]))
        if native { meeting["recordingDetails"] = details } else { shared["recordingDetails"] = details }
        library["meeting"] = .object(meeting)
        var x = JSONObject([("codemyriad.io", .object(library)), ("gocassini.com", .object(shared))])
        let key = native ? "codemyriad.io" : "gocassini.com"
        var domain = try x.object(key)
        domain["transcriptStyles"] = claims["transcriptStyles"]
        domain["transcriptStylePayloads"] = .object(bindings)
        x[key] = .object(domain)
        doc.manifest?["x"] = .object(x)
        let original = try ZirmetoDocument.retitle(raw, existing: doc, title: "Earlier", target: source)
        let imported = try #require(PortableTranscript.read(from: source))
        let note = ImportedNote.make(id: UUID(), displayName: nil, fallbackTitle: "Earlier", sha256: "", importedAt: Date(),
                                     audio: .init(filename: source.lastPathComponent, duration: 1), document: imported)
        return (original, note)
    }

    @Test(arguments: ["running", "failed", "missing", "done", "queued"], [false, true])
    func exportingEmptyPlaceholdersPreservesOnlyBoundAlternates(status: String, native: Bool) throws {
        let dir = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("original.opus")
        let (doc, note) = try emptyPair(at: source, status: status, native: native)
        let before = try Data(contentsOf: source)
        let oldDefault = try #require(doc.defaultId)
        let alternate = try #require(doc.variants.first?.id)
        let hash = try #require(doc.variants.first?.descriptor["payloadRef"]?.object?["sha256"])
        let state = doc.manifest?["x"]?.object?["codemyriad.io"]?.object?["meeting"]?.object?["transcript"]
        let key = native ? "codemyriad.io" : "gocassini.com"
        let done = status == "done"
        #expect(note.status == (done ? .ready : .audioOnly))
        let output = try export(ExportSheetState.portableSnapshot(note), source, to: dir.appendingPathComponent("copy.opus"))
        let current = try #require(output.defaultId)
        let result = try #require(output.manifest?["x"]?.object)
        let saved = try result.object(key)
        let owner = native ? try saved.object("meeting") : saved
        let metadata = try #require(owner["recordingDetails"]?.object?["writingDown"]?.object)
        #expect(result["codemyriad.io"]?.object?["meeting"]?.object?["transcript"] == state)
        #expect(metadata["future"] == .number("9007199254740993"))
        #expect(metadata["transcriptId"] == (done ? .string(current) : nil))
        #expect(metadata["transcriptStyle"] == (done ? .string("clean") : nil))
        for id in [oldDefault, current] {
            #expect(saved["transcriptStyles"]?.object?[id] == (done ? .string("clean") : nil))
            #expect(saved["transcriptStylePayloads"]?.object?[id] == (done ? hash : nil))
        }
        #expect(saved["transcriptStyles"]?.object?[alternate] == (status == "queued" ? nil : .string("verbatim")))
        #expect(saved["transcriptStylePayloads"]?.object?[alternate] == (status == "queued" ? nil : hash))
        #expect(output.variants.prefix(2).map(\.body) == doc.variants.map(\.body))
        #expect(PortableTranscript(output)?.selected?.writingDown?.transcriptStyle == (done ? .clean : nil))
        #expect(try Data(contentsOf: source) == before)
    }

    @Test(arguments: [false, true], [false, true])
    func aRetryPreservesTheBoundAlternateButNotTheFailedDefault(native: Bool, hasWords: Bool) throws {
        let dir = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("original.opus")
        let (doc, imported) = try emptyPair(at: source, status: "failed", native: native)
        #expect(imported.status == .audioOnly)
        #expect(imported.versions?.allSatisfy { $0.writingDown == nil } == true)
        var note = imported
        if hasWords { note.transcript = [TranscriptSegment(text: "Hello", start: 0, end: 0.1)] }
        note.saveTranscriptionVersion(id: UUID(), date: note.createdAt, writingDown: .init(transcriptStyle: .clean))
        note.status = .ready
        let output = try export(ExportSheetState.portableSnapshot(note), source, to: dir.appendingPathComponent("retry.opus"))
        let saved = try #require(PortableTranscript(output))
        #expect(saved.versions.map { $0.writingDown?.transcriptStyle } == [.verbatim, nil, .clean])
        #expect(saved.segments.isEmpty == !hasWords)
        #expect(output.variants.prefix(2).map(\.body) == doc.variants.map(\.body))
    }

    @Test(arguments: ["failed", "queued", "running"])
    func aNewEmptyResultCompletesOnlyItsOwnVersion(previousStatus: String) throws {
        let dir = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var library = try emptyLibrary()
        var previous = try library.object("meeting")
        var state = try previous.object("transcript")
        state["status"] = .string(previousStatus)
        previous["transcript"] = .object(state)
        if previousStatus == "failed" {
            previous["error"] = .object(try JSON.parseObject(#"{"id":"transcribe-failed","action":"Try again"}"#))
        } else {
            previous["etaMinutes"] = .number("3")
        }
        library["meeting"] = .object(previous)
        let source = try original(.object(library), in: dir)
        let before = try Data(contentsOf: source)
        let resultURL = dir.appendingPathComponent("result.opus")
        let doc = try export(result(.verbatim), source, to: resultURL)
        let saved = try #require(PortableTranscript(doc))
        #expect(saved.versions.map { $0.writingDown?.transcriptStyle } == [nil, .verbatim])
        let x = try #require(doc.manifest?["x"]?.object)
        #expect(x["other.example"]?.serialized() == "9007199254740993")
        var expected = library
        var meeting = try expected.object("meeting")
        var transcript = try meeting.object("transcript")
        transcript["status"] = .string("done")
        meeting["transcript"] = .object(transcript)
        meeting["error"] = .null
        meeting["etaMinutes"] = .null
        expected["meeting"] = .object(meeting)
        #expect(x["codemyriad.io"] == .object(expected))
        #expect(try Data(contentsOf: source) == before)

        let next = try export(result(.clean), resultURL, to: dir.appendingPathComponent("next.opus"))
        let versions = try #require(PortableTranscript(next)?.versions)
        #expect(versions.map { $0.writingDown?.transcriptStyle } == [nil, .verbatim, .clean])
    }

    @Test func aLooseStyleHintAndNonemptyWordsCannotPromoteAnEmptyPlaceholder() throws {
        let dir = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = try JSON.parseObject(#"{"schema":1,"meeting":{"transcript":{"status":"none","reference":null}}}"#)
        let source = try original(.object(library), in: dir)
        var loose = result(.clean)
        loose.selectedVersionID = nil
        loose.versions = nil
        let empty = try export(loose, source, to: dir.appendingPathComponent("loose.opus"))
        #expect(empty.manifest?["x"]?.object?["codemyriad.io"] == .object(library))
        #expect(empty.manifest?["x"]?.object?["gocassini.com"]?.object?["transcriptStylePayloads"] == nil)

        loose.transcript = [TranscriptSegment(text: "Hello", start: 0, end: 0.1)]
        let mixed = try export(loose, source, to: dir.appendingPathComponent("mixed.opus"))
        #expect(mixed.manifest?["x"]?.object?["codemyriad.io"] == .object(library))
        #expect(PortableTranscript(mixed)?.selected?.writingDown?.transcriptStyle == .clean)
    }

    @Test func opaqueAndFutureLibrariesStayOpaqueOnExport() throws {
        let future = try JSON.parseObject("""
            {"schema":9,"meeting":{"speakers":[{"id":"s"}],"transcript":{"status":"queued"}}}
            """)
        let malformed = try JSON.parseObject(#"{"schema":1.0,"meeting":{"transcript":{"status":"failed"}}}"#)
        let partial = try JSON.parseObject(#"{"meeting":{"private":"carry"}}"#)
        for library: JSON in [.string("private"), .object(future), .object(malformed), .object(partial)] {
            let dir = try PortableFixtures.temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let source = try original(library, in: dir)
            var note = result(.verbatim)
            note.speakers = [NoteSpeaker(id: "s", name: "Background", background: true)]
            note.versions?[0].speakers = note.speakers ?? []
            note.bookmarks = [Bookmark(atMs: 200)]
            note.userStartedAt = start
            let doc = try export(note, source, to: dir.appendingPathComponent("result.opus"))
            #expect(doc.manifest?["x"]?.object?["codemyriad.io"] == library)
            #expect(PortableTranscript(doc)?.selected?.writingDown?.transcriptStyle == nil)
        }
    }
}
