import Foundation
import ZirmetoNotebook

/// Where the `ProvenanceRecord` of each on-device run of a note is kept for exports, so that a version keeps its own
/// run's record (and language, D53.2) after a later run.
public protocol ProvenanceStoring: Sendable {
    /// The note's run records, oldest first; empty when it has none or they cannot be read.
    func records(_ noteID: UUID) -> [ProvenanceRecord]
    /// Keeps `record` as the note's newest (`ProvenanceRecord.keeping`).
    func save(_ record: ProvenanceRecord, for noteID: UUID, committing: () throws -> Void) throws
}

extension ProvenanceStoring {
    public func save(_ record: ProvenanceRecord, for noteID: UUID) throws {
        try save(record, for: noteID, committing: {})
    }

    /// The note's latest run record; nil when it has none.
    public func load(_ noteID: UUID) -> ProvenanceRecord? { records(noteID).last }

    /// The newest run record that made `transcript`'s words; nil when no run of the note made them.
    public func record(of transcript: [TranscriptSegment], in noteID: UUID) -> ProvenanceRecord? {
        ProvenanceRecord.newest(describing: transcript, in: records(noteID))
    }

    /// The selected version's run. A speaker pass can ask for its words before quote normalization.
    func record(for note: Note, describing transcript: [TranscriptSegment]? = nil) -> ProvenanceRecord? {
        let version = note.versions?.first { $0.id == note.selectedVersionID }
        return ProvenanceRecord.matching(transcript ?? note.transcript, version: version, note: note, runs: records(note.id))
    }

    /// What an export writes as `provenance.speechToText` for `note`: nil unless its transcript is a run's.
    public func provenance(for note: Note) -> TranscriptProvenance? {
        record(for: note)?.provenance(for: note.transcript)
    }
}

extension ProvenanceRecord {
    /// A version ID identifies the run, and its words must still match. Only speaker changes can inherit a
    /// source version's run. An older version without a bound record may consult legacy records only.
    static func matching(_ transcript: [TranscriptSegment], version: TranscriptVersion?, note: Note,
                         runs: [ProvenanceRecord]) -> ProvenanceRecord? {
        guard version != nil || note.selectedVersionID == nil,
              version?.portableID == nil, version?.kind != .imported else { return nil }
        let words = fingerprint(of: transcript)
        var source = version
        var seen = Set<UUID>()
        while let current = source {
            guard seen.insert(current.id).inserted else { return nil }
            if case .unknown = current.kind { return nil }
            if let bound = runs.last(where: { $0.transcriptVersionID == current.id }) {
                return bound.words == words ? bound : nil
            }
            guard let parent = current.derivedFrom ?? current.attributedFrom else {
                if current.kind == .editedPassages { return nil }
                break
            }
            guard let previous = note.versions?.first(where: { $0.id == parent }) else { return nil }
            // Text edits may retain a merge's ancestry. Never match them to a legacy run of the new words.
            if current.kind == .editedPassages, fingerprint(of: previous.segments) != words { return nil }
            source = previous
        }
        let legacy = runs.last { $0.transcriptVersionID == nil && $0.words == words }
        if version?.writingDown?.transcriptStyle != nil, legacy?.provenance.engine != TranscriptProvenance.cohereNanoEngine {
            return nil
        }
        return legacy
    }
}

/// `<note folder>/provenance.json`, beside the note so that it goes with it: a JSON array of the run records, oldest
/// first.
public struct ProvenanceFiles: ProvenanceStoring {
    public static let filename = "provenance.json"

    private let noteDirectory: @Sendable (UUID) -> URL

    public init(noteDirectory: @escaping @Sendable (UUID) -> URL) { self.noteDirectory = noteDirectory }

    public init(notes: NoteStore) { self.init(noteDirectory: { notes.directory(for: $0) }) }

    public func url(for noteID: UUID) -> URL { noteDirectory(noteID).appendingPathComponent(Self.filename) }

    public func records(_ noteID: UUID) -> [ProvenanceRecord] {
        guard let data = try? Data(contentsOf: url(for: noteID)) else { return [] }
        return (try? JSONDecoder().decode([ProvenanceRecord].self, from: data)) ?? []
    }

    public func save(_ record: ProvenanceRecord, for noteID: UUID, committing commit: () throws -> Void) throws {
        let url = url(for: noteID)
        let original: Data?
        do { original = try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { original = nil }
        let previous = original.flatMap { try? JSONDecoder().decode([ProvenanceRecord].self, from: $0) } ?? []
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try DurableFile.write(encoder.encode(ProvenanceRecord.keeping(record, in: previous)), to: url)
        do {
            try commit()
        } catch {
            if let original { try DurableFile.write(original, to: url) }
            else { try FileManager.default.removeItem(at: url) }
            throw error
        }
    }
}

extension NoteStore {
    /// Serialize the sidecar with changes to the note. Only publish the new words
    /// and writing-down facts once both writes can succeed. Never replace a newer edit.
    func commitTranscript(_ id: UUID, record: ProvenanceRecord, provenance: any ProvenanceStoring,
                          stop: StopSignal, _ change: @Sendable (inout Note) -> Void) throws {
        guard var current = note(id) else { throw CocoaError(.fileNoSuchFile) }
        change(&current)
        var record = record
        record.transcriptVersionID = current.selectedVersionID
        try provenance.save(record, for: id) {
            guard stop.request == nil else { throw CancellationError() }
            try save(current)
        }
    }
}
