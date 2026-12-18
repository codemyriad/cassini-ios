import CryptoKit
import Foundation
import Testing
import ZirmetoCore
@testable import ZirmetoNotebook

struct NoteRepositoryStyleRecoveryTests {
    private func importNote(into repository: NoteRepository, empty: Bool,
                            styles: [TranscriptStyle?] = [.verbatim, .clean]) throws -> Note {
        let body = Transcript(empty ? [] : [Word("s", 0, 100, "Hello")], language: "und")
        var bytes = try PortableFixtures.silence()
        var doc: ZirmetoDocument?
        for style in styles {
            bytes = try ZirmetoDocument.create(bytes, transcript: body, title: "Test", processing: JSONObject(),
                                              existing: doc, transcriptStyle: style)
            doc = ZirmetoDocument.read(bytes)
        }
        let verified = try #require(doc)
        let imported = try #require(PortableTranscript(verified))
        let sha = OggOpus.hex(Array(SHA256.hash(data: bytes)))
        let audio = ImportedAudio(filename: "playback.caf", originalFilename: "document.opus", duration: 1)
        let note = ImportedNote.make(id: UUID(), displayName: "Test.opus", fallbackTitle: "Test", sha256: sha,
                                     importedAt: Date(), audio: audio, document: imported)
        try repository.save(note)
        try Data(bytes).write(to: repository.originalAudioURL(for: note))
        return note
    }

    /// Before D127 the imported versions kept their portable IDs and UI state but no style fields.
    private func saveLegacy(_ note: Note, in repository: NoteRepository) throws -> URL {
        var copy = note
        copy.recordingDetails = nil
        for index in copy.versions?.indices ?? 0..<0 { copy.versions?[index].writingDown = nil }
        try repository.save(copy)
        let url = repository.directory(for: note.id).appendingPathComponent(NoteRepository.metadataFilename)
        var json = try JSON.parseObject(String(contentsOf: url, encoding: .utf8))
        var document = try json.object("document")
        document["transcriptStylesRead"] = nil
        json["document"] = .object(document)
        try Data(json.serialized(indent: 2).utf8).write(to: url)
        return url
    }

    @Test(arguments: [true, false])
    func legacyImportRecoversEachStyleWithoutSwitchingVersions(empty: Bool) throws {
        let root = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try NoteRepository(root: root)
        var note = try importNote(into: repository, empty: empty)
        let first = try #require(note.versions?.first)
        note.selectVersion(first.id)
        note.rename(to: "My title")
        note.isFavorite = true
        note.bookmarks = [Bookmark(atMs: 200)]
        let url = try saveLegacy(note, in: repository)
        let original = repository.originalAudioURL(for: note)
        let before = try Data(contentsOf: original)
        let recovered = try #require(try repository.load().notes.first)
        #expect(recovered.versions?.map { $0.writingDown?.transcriptStyle } == [.verbatim, .clean])
        #expect(recovered.recordingDetails?.writingDown?.transcriptStyle == .verbatim)
        #expect(!recovered.showsImportedPlaceholder)
        #expect(!ImportedNote.wantsTranscription(recovered))
        #expect(recovered == note)
        #expect(try Data(contentsOf: original) == before)
        let persisted = try JSONDecoder().decode(Note.self, from: Data(contentsOf: url))
        #expect(persisted == note)
        #expect(try JobRepository(root: root).load().isEmpty)
    }

    @Test func unstyledDefaultKeepsOnlyTheProvenAlternate() throws {
        let root = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try NoteRepository(root: root)
        let note = try importNote(into: repository, empty: false, styles: [.clean, nil])
        _ = try saveLegacy(note, in: repository)
        let loaded = try #require(try repository.load().notes.first)
        #expect(loaded.versions?.map { $0.writingDown?.transcriptStyle } == [.clean, nil])
        #expect(loaded.selectedVersionID == note.selectedVersionID)
        #expect(loaded.recordingDetails?.writingDown == nil)
    }

    @Test(arguments: ["edited", "replaced", "stale", "swapped-ids", "queued", "unreadable-jobs", "unverified", "missing"])
    func unprovenOrBusyImportsStayUntouched(_ reason: String) throws {
        let root = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try NoteRepository(root: root)
        var note = try importNote(into: repository, empty: false)
        let original = repository.originalAudioURL(for: note)
        let jobs = JobRepository(root: root)
        switch reason {
        case "edited":
            note.transcript[0].text = "My correction"
            note.versions?[1].segments = note.transcript
        case "swapped-ids":
            let first = note.versions?[0].portableID
            let second = note.versions?[1].portableID
            note.versions?[0].portableID = second
            note.versions?[1].portableID = first
        case "stale":
            // Even a matching file checksum cannot substitute for audio verification.
            let stale = try PortableFixtures.staleTwin(Array(Data(contentsOf: original)))
            note.sourceSha256 = OggOpus.hex(Array(SHA256.hash(data: stale)))
            try Data(stale).write(to: original)
            #expect(ZirmetoDocument.read(original).state == .staleAudio)
        case "replaced":
            // Same audio, meeting, variant IDs and words, but different source bytes.
            let replacement = root.appendingPathComponent("renamed.opus")
            try ZirmetoDocument.retitle(original, existing: ZirmetoDocument.read(original),
                                         title: "Changed", target: replacement)
            try Data(contentsOf: replacement).write(to: original)
            #expect(ZirmetoDocument.read(original).state == .ok)
        case "queued":
            try jobs.save([Job(noteID: note.id, seq: 1, kind: .transcribeAgain, enqueuedAt: Date())])
        case "unreadable-jobs": try Data("broken".utf8).write(to: jobs.url)
        case "unverified": note.document?.state = .unverified
        case "missing": try FileManager.default.removeItem(at: original)
        default: break
        }
        let url = try saveLegacy(note, in: repository)
        let before = try Data(contentsOf: url)
        let queue = try? Data(contentsOf: jobs.url)
        let loaded = try #require(try repository.load().notes.first)
        #expect(loaded.recordingDetails?.writingDown == nil)
        #expect(loaded.versions?.allSatisfy { $0.writingDown == nil } == true)
        #expect(try Data(contentsOf: url) == before)
        #expect((try? Data(contentsOf: jobs.url)) == queue)
    }

    @Test func anUnstyledLegacyImportSkipsRepeatedHeaderReadsUntilItsOriginalChanges() throws {
        let root = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try NoteRepository(root: root)
        let note = try importNote(into: repository, empty: false, styles: [nil])
        let metadata = try saveLegacy(note, in: repository)
        let original = repository.originalAudioURL(for: note)
        let before = try Data(contentsOf: metadata)
        let bytes = try Data(contentsOf: original)
        var reads = 0
        func readHeader(_ url: URL) -> ZirmetoDocument {
            reads += 1
            return ZirmetoDocument.readMetadataChecked(url)
        }
        let first = try repository.load(readMetadata: readHeader)
        #expect(reads == 1)
        #expect(try repository.load(readMetadata: readHeader) == first)
        #expect(reads == 1)
        let marker = metadata.deletingLastPathComponent().appendingPathComponent(".unstyled-import-v1")
        try Data("broken".utf8).write(to: marker)
        #expect(try repository.load(readMetadata: readHeader) == first)
        #expect(reads == 2)
        // Even a same-length file replacing the original invalidates the negative cache.
        try bytes.write(to: original, options: .atomic)
        #expect(try repository.load(readMetadata: readHeader) == first)
        #expect(reads == 3)
        #expect(try Data(contentsOf: metadata) == before)
        #expect(try Data(contentsOf: original) == bytes)
        try repository.delete(note.id)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func newAndAlreadyRecoveredImportsSkipOriginalFileChecks() throws {
        let root = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try NoteRepository(root: root)
        // A newly imported file with no known style must not look like a legacy import.
        let current = try importNote(into: repository, empty: false, styles: [nil])
        let prior = try importNote(into: repository, empty: true)
        let url = try saveLegacy(prior, in: repository)
        var headers: [URL] = []
        func readHeader(_ url: URL) -> ZirmetoDocument {
            headers.append(url)
            return ZirmetoDocument.readMetadataChecked(url)
        }
        let first = try repository.load(readMetadata: readHeader)
        #expect(headers == [repository.originalAudioURL(for: prior)])
        #expect(first.notes.contains(current))
        #expect(first.notes.contains(prior))
        let persisted = try Data(contentsOf: url)
        headers = []
        let next = try repository.load(readMetadata: readHeader)
        #expect(headers.isEmpty)
        #expect(next == first)
        #expect(try Data(contentsOf: url) == persisted)
    }
}
