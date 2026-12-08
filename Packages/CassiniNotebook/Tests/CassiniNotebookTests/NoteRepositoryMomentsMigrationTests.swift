import CassiniCore
import Foundation
import Testing
@testable import CassiniNotebook

/// D116 upgrade migration: pre-D116 imported notes hydrate and merge portable moments once on load
/// without losing original moments or pre-existing local bookmarks.
struct NoteRepositoryMomentsMigrationTests {
    private let start = Date(timeIntervalSince1970: 1_796_724_000)

    private static func resource(_ name: String) throws -> URL {
        let file = name as NSString
        return try #require(
            Bundle.module.url(forResource: file.deletingPathExtension, withExtension: file.pathExtension, subdirectory: "marked-moments"),
            "Missing Resources/marked-moments/\(name)"
        )
    }

    private func importedNote(bookmarks: [Bookmark] = []) -> Note {
        var note = Note(title: "Marked moments meeting", createdAt: start, audioFilename: "playback.caf")
        note.origin = .importedDocument
        note.originalAudioFilename = "document.opus"
        note.document = DocumentInfo(state: .ok)
        note.meetingTime = .instant(start)
        note.bookmarks = bookmarks
        return note
    }

    private func metadataURL(_ note: Note, _ repository: NoteRepository) -> URL {
        repository.directory(for: note.id).appendingPathComponent(NoteRepository.metadataFilename)
    }

    /// Simulates a pre-D116 `note.json`: no `portableMomentsSynced` key.
    @discardableResult
    private func writePreD116(_ note: Note, _ repository: NoteRepository) throws -> Data {
        try repository.save(note)
        let url = metadataURL(note, repository)
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        object.removeValue(forKey: "portableMomentsSynced")
        let bytes = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try bytes.write(to: url)
        return bytes
    }

    @Test func legacyImportedNoteHydratesMomentsOnceAndRespectsSubsequentDeletion() throws {
        let root = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try NoteRepository(root: root)
        let note = importedNote()
        try writePreD116(note, repository)
        let original = repository.originalAudioURL(for: note)
        try Data(contentsOf: try Self.resource("marked-moments.opus")).write(to: original)

        // First load hydrates portable moments and persists the migration marker.
        let migrated = try #require(try repository.load().notes.first)
        #expect(migrated.portableMomentsSynced)
        #expect(migrated.bookmarks.map(\.atMs) == [0, 4500, 14000])
        #expect(migrated.bookmarks.map(\.label) == ["Kickoff", nil, "Action item"])

        let url = metadataURL(note, repository)
        let persisted = try Data(contentsOf: url)
        let object = try #require(JSONSerialization.jsonObject(with: persisted) as? [String: Any])
        #expect(object["portableMomentsSynced"] as? Bool == true)

        // Warm load does not re-read the source or rewrite note.json.
        let pretty = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try pretty.write(to: url)
        try FileManager.default.removeItem(at: original)
        let warm = try #require(try repository.load().notes.first)
        #expect(warm.bookmarks.map(\.atMs) == [0, 4500, 14000])
        #expect(try Data(contentsOf: url) == pretty)

        // Deleting all bookmarks after migration stays deleted on reload (never resurrected).
        try Data(contentsOf: try Self.resource("marked-moments.opus")).write(to: original)
        var cleared = warm
        cleared.bookmarks = []
        try repository.save(cleared)
        let afterDelete = try #require(try repository.load().notes.first)
        #expect(afterDelete.portableMomentsSynced)
        #expect(afterDelete.bookmarks.isEmpty)
    }

    @Test func legacyImportedNoteWithLocalBookmarksMergesWithoutDataLoss() throws {
        let root = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try NoteRepository(root: root)
        let distinctLocal = Bookmark(time: 9.0, label: "Local note")
        let collidingLocal = Bookmark(time: 4.7, label: "My label on unlabelled moment")
        let note = importedNote(bookmarks: [distinctLocal, collidingLocal])
        try writePreD116(note, repository)
        try Data(contentsOf: try Self.resource("marked-moments.opus")).write(to: repository.originalAudioURL(for: note))

        let migrated = try #require(try repository.load().notes.first)
        #expect(migrated.portableMomentsSynced)
        #expect(migrated.bookmarks.map(\.atMs) == [0, 4500, 9000, 14000])
        #expect(migrated.bookmarks.map(\.label) == ["Kickoff", "My label on unlabelled moment", "Local note", "Action item"])
        #expect(migrated.bookmarks[1].portableID == "10000000-0000-4000-8000-000000000002")
        #expect(migrated.bookmarks[2].id == distinctLocal.id)
    }

    @Test func unmigratedNoteDirectExportAndArchiveMatchPreserveOriginalMoments() throws {
        let root = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let vectorURL = try Self.resource("marked-moments.opus")
        let portable = try #require(PortableTranscript.read(from: vectorURL))

        var note = ImportedNote.make(
            id: UUID(), displayName: "marked-moments.opus", fallbackTitle: "Fallback",
            sha256: "test", importedAt: start,
            audio: ImportedAudio(filename: "playback.caf", originalFilename: "marked-moments.opus", duration: 20),
            document: portable
        )
        // Simulate a pre-D116 decoded note that was not yet migrated on load.
        note.bookmarks = []
        note.portableMomentsSynced = false

        #expect(ArchiveContents.matchesImportedDocument(note, portable),
                "Unmigrated note with empty bookmarks must not trigger destructive archive rewrite")

        let exportedEmpty = root.appendingPathComponent("unmigrated-empty.opus")
        try PortableTranscript.export(note: note, opus: vectorURL, destination: exportedEmpty, unassignedLabel: "Unknown speaker", allowEmpty: true)
        let reimportedEmpty = try #require(PortableTranscript.read(from: exportedEmpty))
        #expect(reimportedEmpty.moments.map(\.atMs) == [0, 4500, 14000])

        // Adding a local bookmark to an unmigrated note merges with original moments on export.
        note.bookmarks = [Bookmark(time: 9.0, label: "Local")]
        #expect(!ArchiveContents.matchesImportedDocument(note, portable))
        let exportedMerged = root.appendingPathComponent("unmigrated-merged.opus")
        try PortableTranscript.export(note: note, opus: vectorURL, destination: exportedMerged, unassignedLabel: "Unknown speaker", allowEmpty: true)
        let reimportedMerged = try #require(PortableTranscript.read(from: exportedMerged))
        #expect(reimportedMerged.moments.map(\.atMs) == [0, 4500, 9000, 14000])
        #expect(reimportedMerged.moments.map(\.label) == ["Kickoff", nil, "Local", "Action item"])
    }

    @Test func legacyImportedNoteWithConflictingNonemptyLabelsPreservesBothAcrossReloadAndExport() throws {
        let root = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try NoteRepository(root: root)
        let vectorURL = try Self.resource("marked-moments.opus")
        let portable = try #require(PortableTranscript.read(from: vectorURL))

        // Imported vector has 0.0s "Kickoff", 4.5s (unlabelled), 14.0s "Action item".
        let duplicateLabelLocal = Bookmark(time: 0.2, label: "Kickoff")
        let conflictingLabelLocal = Bookmark(time: 14.2, label: "Call Alice")
        let note = importedNote(bookmarks: [duplicateLabelLocal, conflictingLabelLocal])
        try writePreD116(note, repository)
        let original = repository.originalAudioURL(for: note)
        try Data(contentsOf: vectorURL).write(to: original)

        // Unmigrated note with a conflicting local label must not match the unmodified original document's moments.
        var unmigrated = note
        unmigrated.portableMomentsSynced = false
        #expect(!ArchiveContents.matchesImportedMoments(unmigrated, CassiniDocument.readMetadataChecked(original)))

        // First load migrates and combines conflicting nonempty labels without duplicating identical ones.
        let migrated = try #require(try repository.load().notes.first)
        #expect(migrated.portableMomentsSynced)
        #expect(migrated.bookmarks.map(\.atMs) == [0, 4500, 14000])
        #expect(migrated.bookmarks.map(\.label) == ["Kickoff", nil, "Action item · Call Alice"])
        #expect(migrated.bookmarks[2].portableID == "10000000-0000-4000-8000-000000000003")

        // Warm reload from persisted note.json keeps both annotations intact.
        let reloaded = try #require(try repository.load().notes.first)
        #expect(reloaded.portableMomentsSynced)
        #expect(reloaded.bookmarks.map(\.atMs) == [0, 4500, 14000])
        #expect(reloaded.bookmarks.map(\.label) == ["Kickoff", nil, "Action item · Call Alice"])

        // Exporting to .opus and re-importing preserves both annotations, portable ID, and unknown fields.
        let exported = root.appendingPathComponent("migrated-conflicting-labels.opus")
        try PortableTranscript.export(
            note: reloaded, opus: original, destination: exported,
            unassignedLabel: "Unknown speaker", allowEmpty: true
        )
        let reimported = try #require(PortableTranscript.read(from: exported))
        #expect(reimported.moments.map(\.atMs) == [0, 4500, 14000])
        #expect(reimported.moments.map(\.label) == ["Kickoff", nil, "Action item · Call Alice"])
        #expect(reimported.moments[2].portableID == "10000000-0000-4000-8000-000000000003")
        #expect(reimported.moments[2].extraFieldsJSON == portable.moments[2].extraFieldsJSON)
    }

    @Test func missingSourceRetriesMomentsMigrationOnNextLoad() throws {
        let root = try PortableFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try NoteRepository(root: root)
        let note = importedNote()
        let legacy = try writePreD116(note, repository)
        let url = metadataURL(note, repository)

        let first = try #require(try repository.load().notes.first)
        #expect(!first.portableMomentsSynced)
        #expect(first.bookmarks.isEmpty)
        #expect(try Data(contentsOf: url) == legacy)

        try Data(contentsOf: try Self.resource("marked-moments-passthrough.opus")).write(to: repository.originalAudioURL(for: note))
        let second = try #require(try repository.load().notes.first)
        #expect(second.portableMomentsSynced)
        #expect(second.bookmarks.map(\.atMs) == [1200, 6000, 12000])
    }
}
