import Foundation
import ZirmetoCore

/// What a note keeps of a Zirmeto document: its trust state, and every transcript variant it could read as a version
/// with the speakers' labels.
///
/// SPEC.md asks a reader to show the transcript of an `unverified` or `stale-audio` file (with its warning) as well
/// as an `ok` one; `unreadable`, `invalid-cassini-metadata` and `unknown-cassini-format` give a document with no
/// transcript. A variant that does not decode never hides the others: the first readable one stands in for an
/// unavailable default, and the unavailable ones are kept with their errors.
public struct PortableTranscript: Hashable, Sendable {
    /// The states whose transcripts a reader shows.
    public static let readableStates: Set<DocumentState> = [.ok, .unverified, .staleAudio]

    public let state: DocumentState
    public let warnings: [String]
    /// `meeting.title`; empty when the manifest has none.
    public let title: String
    /// File creation time, only a sorting fallback.
    public let meetingTime: MeetingTime
    /// D112 (L-87): RFC 3339 timestamp with explicit offset when `startedAtSource == "user"`.
    public let userStartedAt: String?
    /// `meeting.createdAtUtc`.
    public let createdAt: Date?
    /// `meeting.durationMs`, in seconds.
    public let duration: TimeInterval?
    /// The language of the selected transcript as stored (`TranscriptLanguage`); empty when there is none.
    public let language: String
    public let versions: [TranscriptVersion]
    public let selectedVersionID: UUID?
    /// Transcript variants that could not be read, by variant id, with the reason.
    public let unavailableVariants: [String: String]
    /// The OpusTags vendor string of the app that wrote the file.
    public let vendor: String?
    /// `meeting.id`.
    public let meetingID: String?
    /// Portable marked moments (`D116`) from `x["codemyriad.io"].meeting.moments` (or pre-D116 `passthrough.moments`).
    public let moments: [Bookmark]

    public var selected: TranscriptVersion? { versions.first { $0.id == selectedVersionID } }
    public var hasTranscript: Bool { selected != nil }
    public var segments: [TranscriptSegment] { selected?.segments ?? [] }
    public var speakers: [NoteSpeaker] { selected?.speakers ?? [] }

    /// What the note stores about the document.
    public var info: DocumentInfo {
        DocumentInfo(state: state, warnings: warnings, unavailableVariants: unavailableVariants, vendor: vendor,
                     meetingID: meetingID)
    }

    /// Reads, and verifies, the document at `url`; nil when it is plain audio (no portable format marker).
    public static func read(from url: URL) -> PortableTranscript? {
        let document = ZirmetoDocument.readChecked(url)
        guard document.state != .plainAudio else { return nil }
        return PortableTranscript(document, vendor: vendor(of: url))
    }

    /// The note's view of `document`; nil for plain audio.
    public init?(_ document: ZirmetoDocument, vendor: String? = nil) {
        guard document.state != .plainAudio else { return nil }
        state = document.state
        warnings = document.warnings
        self.vendor = vendor
        let meeting = document.manifest?["meeting"]?.object
        meetingID = meeting?["id"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        title = document.title
        meetingTime = MeetingTime.read(document)
        userStartedAt = MeetingTime.readUserStartedAt(document)
        createdAt = meeting?["createdAtUtc"]?.string.flatMap(Self.instant)
        duration = (try? meeting?.number("durationMs")).map { Double($0) / 1000 }
        var unavailable: [String: String] = [:]
        var versions: [TranscriptVersion] = []
        var selectedID: UUID?
        var language = ""
        if Self.readableStates.contains(document.state) {
            let defaultID = document.defaultId
            let styles = document.transcriptStyles
            let roster = Self.roster(document)
            let stored = Dictionary(roster.compactMap { item -> (Data, Int)? in
                guard let value = try? item.entry.number("colourIndex") else { return nil }
                return (Data(item.id.utf8), Int(value))
            }, uniquingKeysWith: { first, _ in first })
            var allocator = SpeakerColourAllocator(exactAssignments: stored)
            // A document owns one palette: later variants reserve new identities without renumbering history.
            for variant in document.variants {
                guard let transcript = variant.transcript else { continue }
                for id in SpeakerColourOrder.earliest(transcript.words, id: { $0.speaker }, start: { Double($0.startMs) }) {
                    _ = allocator.reserve(id)
                }
            }
            for item in roster { _ = allocator.reserve(item.id) }
            let entries = Dictionary(roster.map { (Data($0.id.utf8), $0.entry) }, uniquingKeysWith: { first, _ in first })
            let backgroundIDs = Self.backgroundSpeakerIDs(document)
            for variant in document.variants {
                guard let transcript = variant.transcript else {
                    unavailable[variant.id] = variant.error ?? "unavailable"
                    continue
                }
                var version = TranscriptVersion(kind: .imported, segments: Self.segments(transcript, document),
                                                speakers: Self.speakers(transcript, roster: entries, indices: allocator.byteAssignments, backgroundIDs: backgroundIDs), language: transcript.language)
                version.portableID = variant.id
                if let style = styles[Data(variant.id.utf8)] {
                    version.writingDown = .init(transcriptStyle: style)
                }
                versions.append(version)
                // The default when it decodes, else the first variant that does.
                if defaultID.map({ $0.utf8.elementsEqual(variant.id.utf8) }) == true || selectedID == nil {
                    selectedID = version.id
                    language = transcript.language
                }
            }
        }
        self.versions = versions
        selectedVersionID = selectedID
        self.language = language
        unavailableVariants = unavailable
        moments = Self.readableStates.contains(document.state) ? Self.moments(in: document) : []
    }

    /// The OpusTags vendor string of the file; nil when its headers cannot be read.
    public static func vendor(of url: URL) -> String? {
        guard let tags = try? OggOpus.headers(FileSource(url)).tags, tags.count >= 12 else { return nil }
        let length = Int(UInt32(bitPattern: OggOpus.u32(tags, 8)))
        guard length <= tags.count - 12 else { return nil }
        return String(validating: tags[12..<12 + length], as: UTF8.self)
    }

    private static func instant(_ text: String) -> Date? {
        (try? Date(text, strategy: .iso8601))
            ?? (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }

    private static func roster(_ document: ZirmetoDocument) -> [(id: String, entry: JSONObject)] {
        (document.manifest?["speakers"]?.array ?? []).compactMap { value in
            guard let entry = value.object, let id = entry["id"]?.string else { return nil }
            return (id, entry)
        }
    }

    /// Background speaker ids from either manifest `speakers[]` or desktop `x["codemyriad.io"].meeting.speakers[]` (D112 / L-86).
    private static func backgroundSpeakerIDs(_ document: ZirmetoDocument) -> Set<Data> {
        var ids = Set<Data>()
        for entry in document.manifest?["speakers"]?.array ?? [] {
            if let obj = entry.object, let id = obj["id"]?.string, obj["background"]?.bool == true {
                ids.insert(Data(id.utf8))
            }
        }
        if let desktopSpeakers = document.manifest?["x"]?.object?["codemyriad.io"]?.object?["meeting"]?.object?["speakers"]?.array {
            for entry in desktopSpeakers {
                if let obj = entry.object, let id = obj["id"]?.string, obj["background"]?.bool == true {
                    ids.insert(Data(id.utf8))
                }
            }
        }
        return ids
    }

    /// Portable marked moments (`D116`): reads `x["codemyriad.io"].meeting.moments` or falls back to
    /// pre-D116 `x["codemyriad.io"].passthrough.moments` when `meeting.moments` is absent.
    public static func moments(in document: ZirmetoDocument) -> [Bookmark] {
        guard let cm = document.manifest?["x"]?.object?["codemyriad.io"]?.object else { return [] }
        let meetingMoments = cm["meeting"]?.object?["moments"]?.array
        let passthroughMoments = cm["passthrough"]?.object?["moments"]?.array
        guard let raw = meetingMoments ?? passthroughMoments else { return [] }
        var parsed: [Bookmark] = []
        for item in raw {
            guard let obj = item.object, let atMs = portableAtMs(obj["atMs"]) else { continue }
            let rawID = obj["id"]?.string.flatMap {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
            }
            let uuid = rawID.flatMap(UUID.init(uuidString:)) ?? UUID()
            let label = Bookmark.normalizedLabel(obj["label"]?.string)
            let extras = obj.pairs.filter { $0.key != "id" && $0.key != "atMs" && $0.key != "label" }
            let extraJSON = extras.isEmpty ? nil : JSON.object(JSONObject(extras)).serialized()
            parsed.append(Bookmark(id: uuid, atMs: atMs, label: label, portableID: rawID, extraFieldsJSON: extraJSON))
        }
        return parsed.sorted { $0.atMs < $1.atMs }
    }

    private static func portableAtMs(_ value: JSON?) -> Int64? {
        guard case .number(let text) = value,
              !text.isEmpty,
              text.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
              let parsed = Int64(text),
              parsed <= Bookmark.maxAtMs else { return nil }
        return parsed
    }

    /// Speakers retain canonical word order and the document-wide, byte-exact palette.
    private static func speakers(_ transcript: Transcript, roster: [Data: JSONObject], indices: [Data: Int],
                                 backgroundIDs: Set<Data> = []) -> [NoteSpeaker] {
        var seen = Set<Data>()
        return transcript.words.compactMap { word in
            let id = Data(word.speaker.utf8)
            guard seen.insert(id).inserted else { return nil }
            let entry = roster[id]
            let label = entry?["label"]?.string ?? word.speaker
            let provenance = (entry?["provenance"]?.string).flatMap { NoteSpeaker.Provenance(rawValue: $0) }
                ?? (DefaultLabels.isDefault(id: word.speaker, label: label) ? .unnamed : .source)
            return NoteSpeaker(id: word.speaker, name: label, colourIndex: indices[id], provenance: provenance,
                               background: backgroundIDs.contains(id))
        }
    }

    /// Words grouped into segments (`TranscriptSegment.segments(of:label:)`), named by the manifest's labels.
    private static func segments(_ transcript: Transcript, _ document: ZirmetoDocument) -> [TranscriptSegment] {
        let bounded = document.manifest?["provenance"]?.object?["wordTimings"]?.object?["endsBoundedByAudio"]?.bool == true
        return TranscriptSegment.segments(of: transcript.words) { document.speakerLabel($0) }.map { original in
            var segment = original
            segment.wordEndsBoundedByAudio = bounded ? true : nil
            return segment
        }
    }
}

public enum PortableExportError: Error, Equatable, Sendable {
    /// The note has no words to put in a document.
    case noTranscript
    /// The words do not fit in one transcript body, or beside what the file already carries.
    case tooLong
}

extension PortableTranscript {
    /// The states of a source whose transcripts a reader shows but its audio does not vouch for: an export never
    /// seals their variants as verified.
    public static let untrustedStates: Set<DocumentState> = [.unverified, .staleAudio]

    /// Writes `opus` to `destination` with the note's transcript added as the new default variant. A verified source
    /// keeps every earlier variant and gets the note's title and speaker names. Any other source is sealed afresh over
    /// the same audio: it keeps its foreign tags and, from an unverified or stale manifest, its private `x` data,
    /// unknown members, meeting id and meeting details verbatim (`ZirmetoDocument.seal`), but none of its variants.
    /// The variant's language is the note's as it is (`TranscriptLanguage`): the run's, or an imported variant's value as
    /// stored. `processing` is the variant's provenance record (`ExportProvenance`). `source` is the document at `opus` when the
    /// caller has read (and verified) it already. Returns the new variant's id. The source is never changed.
    ///
    /// Passages without a speaker are the speaker `unassigned` (`ExportTranscript.unassignedSpeaker`). When a word uses
    /// it and the manifest has no entry for it yet, its entry is labelled `unassignedLabel`, the label the app shows
    /// such passages under in the user's language (D47: written when produced, shown as stored). An entry a verified
    /// source already has keeps its stored label, unless the note names a speaker `unassigned` (one read from that
    /// entry, perhaps renamed), whose name it gets as any other speaker's.
    @discardableResult
    public static func export(note: Note, opus: URL, destination: URL, unassignedLabel: String,
                              processing: JSONObject = ExportProvenance.userEdited,
                              source known: ZirmetoDocument? = nil, allowEmpty: Bool = false) throws -> String? {
        let source = known ?? ZirmetoDocument.read(opus)
        let transcript = Transcript(words(of: note), language: note.language)
        guard allowEmpty || !transcript.words.isEmpty else { throw PortableExportError.noTranscript }
        guard WordBodyBudget.fits(transcript.words, language: transcript.language) else { throw PortableExportError.tooLong }
        var style = note.recordingDetails?.writingDown?.transcriptStyle
        if transcript.words.isEmpty {
            let selected = note.versions?.first { $0.id == note.selectedVersionID }
            if !note.showsStyledNoSpeechResult || selected?.writingDown?.transcriptStyle != style { style = nil }
        }
        let palette = Note.assignColourIndices(note.speakers ?? [], order: SpeakerColourOrder.earliest(transcript.words,
            id: { $0.speaker }, start: { Double($0.startMs) }))
        let labels = Dictionary(palette.map { ($0.byteID, $0.name) }, uniquingKeysWith: { first, _ in first })
        let hintEntries = palette.map { speaker -> (Data, JSONObject) in
            var hint = JSONObject([("provenance", .string(speaker.provenance.rawValue))])
            if let index = speaker.colourIndex { hint["colourIndex"] = .int(index) }
            if speaker.background { hint["background"] = .bool(true) }
            return (speaker.byteID, hint)
        }
        let backgroundByID = Dictionary(palette.map { ($0.byteID, $0.background) }, uniquingKeysWith: { first, _ in first })
        let hints = Dictionary(hintEntries, uniquingKeysWith: { first, _ in first })
        var existing: ZirmetoDocument?
        var carried: ZirmetoDocument?
        if source.state == .ok, var manifest = source.manifest {
            if var meeting = manifest["meeting"]?.object {
                meeting["title"] = .string(note.title)
                manifest["meeting"] = .object(meeting)
            }
            if let speakers = manifest["speakers"]?.array {
                manifest["speakers"] = .array(speakers.map { entry in
                    guard var speaker = entry.object, let id = speaker["id"]?.string, let label = labels[Data(id.utf8)] else { return entry }
                    speaker["label"] = .string(label)
                    if let hint = hints[Data(id.utf8)] {
                        for (key, value) in hint.pairs { speaker[key] = value }
                    }
                    if backgroundByID[Data(id.utf8)] != true {
                        speaker["background"] = nil
                    }
                    return .object(speaker)
                })
            }
            if ZirmetoDocument.canEditLibraryMetadata(in: manifest["x"]),
               var x = manifest["x"]?.object,
               var cm = x["codemyriad.io"]?.object,
               var xMeeting = cm["meeting"]?.object,
               let xSpeakers = xMeeting["speakers"]?.array {
                var changed = false
                let updatedXSpeakers = xSpeakers.map { entry -> JSON in
                    guard var speaker = entry.object, let id = speaker["id"]?.string,
                          let isBg = backgroundByID[Data(id.utf8)] else { return entry }
                    let wasBg = speaker["background"]?.bool == true
                    guard wasBg != isBg else { return entry }
                    changed = true
                    speaker["background"] = isBg ? .bool(true) : nil
                    return .object(speaker)
                }
                if changed {
                    xMeeting["speakers"] = .array(updatedXSpeakers)
                    cm["meeting"] = .object(xMeeting)
                    x["codemyriad.io"] = .object(cm)
                    manifest["x"] = .object(x)
                }
            }
            var updated = source
            updated.manifest = manifest
            existing = updated
        } else if untrustedStates.contains(source.state) {
            carried = source
        } else if source.state == .plainAudio, transcript.words.isEmpty, style != nil,
                  let library = emptyRecordingLibrary(note) {
            // Carry the actual recording's session only when D112 or D116 already
            // requires a Library pocket. Ordinary recordings remain shared-only.
            var recording = source
            recording.manifest = JSONObject([("x", .object(JSONObject([("codemyriad.io", .object(library))])))])
            carried = recording
        }
        let fits = try existing.map { try WordBodyBudget.fitsHeader(transcript, beside: $0) }
            ?? WordBodyBudget.fitsHeader(transcript, sealing: FileSource(opus), carrying: carried)
        guard fits else { throw PortableExportError.tooLong }
        // Only a new entry takes it: the seal labels the speakers the manifest does not have yet.
        var newLabels = labels
        if newLabels[Data(ExportTranscript.unassignedSpeaker.utf8)] == nil { newLabels[Data(ExportTranscript.unassignedSpeaker.utf8)] = unassignedLabel }
        let exportedMoments: [JSONObject]
        if note.origin == .importedDocument, !note.portableMomentsSynced, Self.readableStates.contains(source.state) {
            exportedMoments = Self.portableMoments(from: Bookmark.merged(imported: Self.moments(in: source), local: note.bookmarks))
        } else {
            exportedMoments = Self.portableMoments(of: note)
        }
        return try ZirmetoDocument.create(opus, transcript: transcript, title: note.title, processing: processing,
                                          existing: existing, speakerLabels: [:], carrying: carried,
                                          recordedAt: (note.origin == .recorded || note.origin == .recovered) ? note.meetingTime.instant : nil,
                                          userStartedAt: note.userStartedAt,
                                          moments: exportedMoments,
                                          speakerLabelsByID: newLabels, speakerHintsByID: hints,
                                          transcriptStyle: style, target: destination).defaultId
    }

    /// D127 needs a complete schema 1 record to disambiguate an empty result from a
    /// placeholder when Library metadata is present. Never invent a Received session,
    /// upgrade a foreign pocket or fabricate the facts of a native write-down.
    private static func emptyRecordingLibrary(_ note: Note) -> JSONObject? {
        guard note.origin == .recorded || note.origin == .recovered,
              note.versions?.first(where: { $0.id == note.selectedVersionID })?.isLocalTranscript == true,
              !note.bookmarks.isEmpty || note.userStartedAt.map(ZirmetoDocument.isValidStartedAt) == true else { return nil }
        // The catalogue date supplies a name prefix only. In particular a
        // recovered note's creation time is not evidence of its recording start.
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd--HH.mm-"
        let prefix = formatter.string(from: note.createdAt)
        let transcript = JSONObject([("status", .string("done")), ("reference", .null)])
        let meeting = JSONObject([
            ("version", .int(1)), ("title", NoteTitles.clean(note.title).map(JSON.string) ?? .null),
            ("titleSource", .string(note.titleSource.rawValue)), ("speakers", .array([])),
            ("transcript", .object(transcript)), ("etaMinutes", .null), ("error", .null),
            ("quoteOverride", .null), ("received", .null)
        ])
        return JSONObject([
            ("schema", .int(1)), ("sessionId", .string(note.id.uuidString)),
            ("origin", .string("Recording")), ("revision", .int(1)), ("namePrefix", .string(prefix)),
            ("meeting", .object(meeting))
        ])
    }

    /// Serializes `note.bookmarks` into `D116` `x["codemyriad.io"].meeting.moments` objects: sorted ascending by `atMs`,
    /// 1 s deduped, always emitting a non-empty `id`, omitting `label` when absent/legacy, and preserving unknown fields.
    static func portableMoments(of note: Note) -> [JSONObject] {
        portableMoments(from: note.bookmarks)
    }

    static func portableMoments(from bookmarks: [Bookmark]) -> [JSONObject] {
        let sorted = bookmarks.sorted { $0.atMs < $1.atMs }
        var deduped: [Bookmark] = []
        for bookmark in sorted {
            if let last = deduped.last, abs(bookmark.atMs - last.atMs) < Note.momentDedupeWindowMs {
                deduped[deduped.count - 1].label = Bookmark.mergedLabel(last.label, with: bookmark.label)
                continue
            }
            deduped.append(bookmark)
        }
        return deduped.map { bookmark in
            var obj = JSONObject([
                ("id", .string(bookmark.resolvedPortableID)),
                ("atMs", .int(bookmark.atMs)),
            ])
            if let label = Bookmark.normalizedLabel(bookmark.label) {
                obj["label"] = .string(label)
            }
            if let extraJSON = bookmark.extraFieldsJSON, let extras = try? JSON.parseObject(extraJSON) {
                for (key, value) in extras.pairs where key != "id" && key != "atMs" && key != "label" {
                    obj[key] = value
                }
            }
            return obj
        }
    }

    /// The note's words; a passage without word timing becomes words that each span the whole passage, and one
    /// without a speaker is `ExportTranscript.unassignedSpeaker`'s.
    static func words(of note: Note) -> [Word] {
        note.transcript.flatMap { segment -> [Word] in
            let id = segment.speakerID ?? ExportTranscript.unassignedSpeaker
            let source = segment.words.isEmpty ? [TimedWord(text: segment.text, start: segment.start, end: segment.end)] : segment.words
            // A source run may contain several words. Each keeps the run's range; never invent subword timing.
            return source.flatMap { word in
                word.text.split(whereSeparator: \.isWhitespace).map {
                    Word(id, Int64((word.start * 1000).rounded()), Int64((word.end * 1000).rounded()), String($0),
                         lowConfidenceSpeaker: word.lowConfidenceSpeaker == true)
                }
            }
        }
    }
}

extension Note {
    /// Whether the note shows its selected version as it was read from the imported document.
    public var showsImportedVersion: Bool {
        shownVersionIndex.map { versions?[$0].portableID != nil } ?? false
    }

    /// Whether the note shows an imported version as read and has no local results to save.
    public var holdsOnlyImportedVersions: Bool {
        showsImportedVersion && !(versions ?? []).contains(where: \.isLocalTranscript)
    }
}

extension TranscriptVersion {
    /// A completed no-speech result with a recorded decoder style also needs its own portable variant.
    package var isLocalTranscript: Bool {
        portableID == nil && (!segments.isEmpty || (kind == .transcription && writingDown?.transcriptStyle != nil))
    }
}
