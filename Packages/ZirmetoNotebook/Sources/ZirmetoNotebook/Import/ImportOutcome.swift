import Foundation

/// How an import ended (Android `ImportOutcome`). A rejected import left nothing behind.
public enum ImportOutcome: Hashable, Sendable {
    /// A new note.
    case created(UUID)
    /// A live note already has these bytes; nothing was added.
    case existing(UUID)
    case rejected(ImportFailureKind)

    /// The note the import leads to: the new one or the one that was already there.
    public var noteID: UUID? {
        switch self {
        case .created(let id), .existing(let id): id
        case .rejected: nil
        }
    }

    public var failure: ImportFailureKind? {
        if case .rejected(let kind) = self { kind } else { nil }
    }
}

/// The audio an import found, as the note keeps it.
public struct ImportedAudio: Hashable, Sendable {
    /// The file the note plays.
    public var filename: String
    /// The file as imported, when the note plays a decoded copy of it.
    public var originalFilename: String?
    public var duration: TimeInterval
    public var waveform: [Float]
    public var state: AudioState

    public init(filename: String, originalFilename: String? = nil, duration: TimeInterval, waveform: [Float] = [],
                state: AudioState = .plain) {
        self.filename = filename; self.originalFilename = originalFilename; self.duration = duration
        self.waveform = waveform; self.state = state
    }
}

/// Builds the note of an import (Android `ImportRepository.insert` and `DocumentRepository.catalogueDocument`).
public enum ImportedNote {
    public static func make(id: UUID, displayName: String?, fallbackTitle: String, sha256: String, importedAt: Date,
                            audio: ImportedAudio, document: PortableTranscript? = nil,
                            sourceModifiedAt: Date? = nil) -> Note {
        let received = ImportTitles.title(displayName: displayName, fallback: "")
        var note = Note(id: id, title: received.isEmpty ? fallbackTitle : received,
                        createdAt: importedAt, audioFilename: audio.filename)
        // A file's own name or title is the person's (`.user`); only the placeholder of a nameless one is ours.
        if received.isEmpty { note.titleSource = .meetingWindow }
        note.originalAudioFilename = audio.originalFilename
        note.duration = audio.duration
        note.waveform = audio.waveform
        note.audio = audio.state
        note.meetingTime = .unknown
        note.sourceModifiedAt = sourceModifiedAt
        note.origin = .imported
        note.sourceSha256 = sha256
        guard let document else { return note }
        note.origin = .importedDocument
        note.document = document.info
        note.meetingTime = document.meetingTime
        note.userStartedAt = document.userStartedAt
        note.bookmarks = document.moments
        if let title = NoteTitles.fit(document.title) { note.rename(to: title) }
        if let createdAt = document.createdAt { note.createdAt = createdAt }
        if let duration = document.duration { note.duration = duration }
        if document.hasTranscript {
            note.language = document.language
            note.transcript = document.segments
            note.speakers = document.speakers
            note.versions = document.versions
            note.selectedVersionID = document.selectedVersionID
            note.setWritingDown(document.selected?.writingDown)
            note.status = note.showsImportedPlaceholder ? .audioOnly : .ready
        }
        return note
    }

    /// Opening a verified document is read-only, even when its only version is an empty
    /// recording placeholder. Plain audio imports retain the user's automatic setting.
    public static func wantsTranscription(_ note: Note) -> Bool {
        if note.document?.state == .ok && note.showsImportedVersion { return false }
        return note.transcript.isEmpty && !note.showsStyledNoSpeechResult && note.audio.isPlayable &&
            note.document?.state != .unknownFormat
    }
}
