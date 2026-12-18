import Foundation
import ZirmetoCore

/// What a load found: the readable notes, newest first, and the note directories whose `note.json` could not be used.
/// Those stay on disk untouched.
public struct LoadReport: Sendable, Equatable {
    public var notes: [Note]
    public var unreadable: [URL]
    public init(notes: [Note] = [], unreadable: [URL] = []) { self.notes = notes; self.unreadable = unreadable }
    public var unreadableCount: Int { unreadable.count }
}

/// One durable metadata document per note, at `<root>/<id>/note.json`. A damaged document never hides other notes.
public struct NoteRepository: Sendable {
    public static let metadataFilename = "note.json"

    public let root: URL
    public init(root: URL) throws {
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    public func directory(for id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    public func audioURL(for note: Note) -> URL { directory(for: note.id).appendingPathComponent(note.audioFilename) }
    public func originalAudioURL(for note: Note) -> URL {
        note.originalAudioFilename.map { directory(for: note.id).appendingPathComponent($0) } ?? audioURL(for: note)
    }

    public func save(_ note: Note) throws {
        guard Self.isValid(note) else { throw RepositoryError.invalidDocument }
        let folder = directory(for: note.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try DurableFile.write(encoder.encode(note), to: folder.appendingPathComponent(Self.metadataFilename))
    }

    /// Reads every note, after finishing the deletes Zirmeto closed in the middle of.
    public func load() throws -> LoadReport {
        try load(readMetadata: ZirmetoDocument.readMetadataChecked)
    }

    func load(readMetadata: (URL) -> ZirmetoDocument) throws -> LoadReport {
        let folders = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        removeInterruptedDeletes(in: folders)
        var report = LoadReport()
        // Only a legacy candidate needs this snapshot. An unreadable queue blocks recovery.
        lazy var jobs = try? Set(JobRepository(root: root).load().map(\.noteID))
        for folder in folders where UUID(uuidString: folder.lastPathComponent) != nil {
            do {
                let stored = try JSONDecoder().decode(StoredNote.self, from: Data(contentsOf: folder.appendingPathComponent(Self.metadataFilename)))
                var note = stored.note
                guard note.id.uuidString == folder.lastPathComponent, Self.isValid(note) else { throw RepositoryError.invalidDocument }
                let needsMeetingTime = note.origin == .importedDocument && !stored.hadMeetingTime
                let needsMoments = note.origin == .importedDocument && !note.portableMomentsSynced
                let needsStyles = Self.needsImportedStyles(note) && jobs?.contains(note.id) == false
                if needsMeetingTime || needsMoments || needsStyles {
                    let original = originalAudioURL(for: note)
                    let check = needsStyles ? UnstyledImport(original) : nil
                    if !needsMeetingTime, !needsMoments, check?.unchanged == true {
                        report.notes.append(note)
                        continue
                    }
                    let metadata = readMetadata(original)
                    if PortableTranscript.readableStates.contains(metadata.state), metadata.manifest != nil {
                        let restored = needsStyles && Self.recoverStyles(&note, header: metadata, original: original)
                        if let check, metadata.state == .unverified, metadata.warnings.isEmpty,
                           metadata.transcriptStyles.isEmpty, let id = note.document?.meetingID,
                           metadata.manifest?["meeting"]?.object?["id"]?.string?.utf8.elementsEqual(id.utf8) == true {
                            check.remember(original)
                        }
                        if needsMeetingTime {
                            note.meetingTime = MeetingTime.read(metadata)
                        }
                        if needsMoments {
                            note.bookmarks = Bookmark.merged(imported: PortableTranscript.moments(in: metadata), local: note.bookmarks)
                            note.portableMomentsSynced = true
                        }
                        // A valid manifest can also establish that the start is unknown or that there are no portable moments.
                        // Persist either result once. Failed I/O or unsupported/damaged metadata never replaces existing values.
                        // A failed metadata save leaves the legacy file intact and eligible for another attempt.
                        if needsMeetingTime || needsMoments || restored { try? save(note) }
                    }
                }
                report.notes.append(note)
            } catch {
                report.unreadable.append(folder)
            }
        }
        report.notes.sort { $0.sortDate > $1.sortDate }
        report.unreadable.sort { $0.lastPathComponent < $1.lastPathComponent }
        return report
    }

    /// An absent style is common on old imports. Cache only the absence,
    /// outside note.json, so loading a library doesn't read all those original
    /// headers again. Never use a file stamp as proof of a positive result.
    private struct UnstyledImport {
        private let url: URL
        private let stamp: Data
        init?(_ original: URL) {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: original.path),
                  attrs[.type] as? FileAttributeType == .typeRegular,
                  let size = attrs[.size] as? NSNumber, let id = attrs[.systemFileNumber] as? NSNumber,
                  let modified = attrs[.modificationDate] as? Date else { return nil }
            url = original.deletingLastPathComponent().appendingPathComponent(".unstyled-import-v1")
            stamp = Data("\(id):\(size):\(modified.timeIntervalSince1970.bitPattern)".utf8)
        }
        var unchanged: Bool {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attrs[.type] as? FileAttributeType == .typeRegular,
                  (attrs[.size] as? NSNumber)?.intValue == stamp.count,
                  let file = try? FileHandle(forReadingFrom: url) else { return false }
            defer { try? file.close() }
            return (try? file.read(upToCount: stamp.count + 1)) == stamp
        }
        func remember(_ original: URL) {
            guard Self(original)?.stamp == stamp else { return }
            // Disposable cache only. A failed write just means a later recheck.
            try? stamp.write(to: url, options: .atomic)
        }
    }

    private static func needsImportedStyles(_ note: Note) -> Bool {
        guard note.origin == .importedDocument, note.document?.state == .ok,
              note.document?.transcriptStylesRead == nil, note.document?.unavailableVariants.isEmpty == true,
              note.document?.meetingID != nil,
              note.sourceSha256?.utf8.count == 64, note.status == .ready, note.trashedAt == nil,
              note.trashedJob == nil, note.recordingDetails?.writingDown == nil,
              let index = note.shownVersionIndex, let versions = note.versions,
              note.language.utf8.elementsEqual(versions[index].language.utf8) else { return false }
        return versions.allSatisfy { $0.kind == .imported && $0.portableID?.isEmpty == false && $0.writingDown == nil }
    }

    /// The header only rules out files without styles. Recover nothing until the
    /// verified bytes and each stored version match, including identical empty bodies.
    private static func recoverStyles(_ note: inout Note, header: ZirmetoDocument, original: URL) -> Bool {
        guard var versions = note.versions, let selected = note.shownVersionIndex, let sha256 = note.sourceSha256,
              let meeting = note.document?.meetingID,
              header.manifest?["meeting"]?.object?["id"]?.string?.utf8.elementsEqual(meeting.utf8) == true,
              !header.transcriptStyles.isEmpty,
              let verified = ZirmetoDocument.readOriginal(original, sha256: sha256),
              let source = PortableTranscript(verified), source.meetingID?.utf8.elementsEqual(meeting.utf8) == true,
              source.unavailableVariants.isEmpty, source.versions.count == versions.count,
              source.versions.contains(where: { $0.writingDown?.transcriptStyle != nil }) else { return false }
        for index in versions.indices {
            let saved = versions[index], imported = source.versions[index]
            guard let id = saved.portableID, imported.portableID?.utf8.elementsEqual(id.utf8) == true,
                  saved.language.utf8.elementsEqual(imported.language.utf8), saved.speakers == imported.speakers,
                  sameImportedSegments(saved.segments, imported.segments) else { return false }
            versions[index].writingDown = imported.writingDown
        }
        note.versions = versions
        note.setWritingDown(versions[selected].writingDown)
        note.document?.transcriptStylesRead = true
        return true
    }

    /// Import mints UI UUIDs for segments and words. All saved content must still match.
    private static func sameImportedSegments(_ saved: [TranscriptSegment], _ imported: [TranscriptSegment]) -> Bool {
        guard saved.count == imported.count else { return false }
        return zip(saved, imported).allSatisfy { left, right in
            guard left.text.utf8.elementsEqual(right.text.utf8), left.words.count == right.words.count else { return false }
            var normalized = right
            normalized.id = left.id
            for index in left.words.indices {
                guard left.words[index].text.utf8.elementsEqual(right.words[index].text.utf8) else { return false }
                normalized.words[index].id = left.words[index].id
            }
            return normalized == left
        }
    }

    /// Inspect root-key presence using the same decoder/map as Note, without parsing its transcript JSON twice.
    /// Explicit values (including unknown or null) are cached facts; only a genuinely absent key needs backfill.
    private struct StoredNote: Decodable {
        let note: Note
        let hadMeetingTime: Bool

        private enum Keys: String, CodingKey { case meetingTime }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            hadMeetingTime = container.contains(.meetingTime)
            note = try Note(from: decoder)
        }
    }

    /// Deletes the note's directory. It is first renamed out of the notes (`<id>.purging`), in one atomic step, so a
    /// delete that Zirmeto closed in the middle of never leaves audio without its `note.json` for a launch to rebuild
    /// into a note again; the next `load` finishes it. A directory that is already gone counts as deleted, as on
    /// Android.
    public func delete(_ id: UUID) throws {
        let fileManager = FileManager.default
        let doomed = purgingDirectory(for: id)
        if fileManager.fileExists(atPath: doomed.path) { try fileManager.removeItem(at: doomed) }
        let directory = directory(for: id)
        guard fileManager.fileExists(atPath: directory.path) else { return }
        try fileManager.moveItem(at: directory, to: doomed)
        try? fileManager.removeItem(at: doomed) // Gone from the notes already; a leftover goes at the next load.
    }

    private static let purgingSuffix = ".purging"

    private func purgingDirectory(for id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString + Self.purgingSuffix, isDirectory: true)
    }

    /// Finishes the deletes that Zirmeto closed in the middle of.
    private func removeInterruptedDeletes(in folders: [URL]) {
        for folder in folders where folder.lastPathComponent.hasSuffix(Self.purgingSuffix)
            && UUID(uuidString: String(folder.lastPathComponent.dropLast(Self.purgingSuffix.count))) != nil {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// A file name a note may point at inside its own directory: no paths, no hidden files, never the metadata itself.
    public static func isAllowedFilename(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, name.unicodeScalars.count <= 64, name != metadataFilename else { return false }
        func isASCIIAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
            ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar)
        }
        return isASCIIAlphanumeric(first)
            && name.unicodeScalars.allSatisfy { isASCIIAlphanumeric($0) || $0 == "." || $0 == "_" || $0 == "-" }
    }

    static func isValid(_ note: Note) -> Bool {
        isAllowedFilename(note.audioFilename)
            && (note.originalAudioFilename.map(isAllowedFilename) ?? true)
            && note.duration.isFinite && note.duration >= 0
    }
}

public enum RepositoryError: LocalizedError {
    case invalidDocument
    public var errorDescription: String? { "This recording’s metadata is not supported or is damaged. Its files have been preserved." }
}
