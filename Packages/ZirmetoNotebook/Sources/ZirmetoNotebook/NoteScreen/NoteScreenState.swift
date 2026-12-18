import Foundation

/// A question the Note screen asks before it acts, or a change it refuses.
public enum NoteDialog: Codable, Hashable, Sendable {
    /// A rename, merge, version change or passage edit that `ReadOnlyReason` does not allow now.
    case readOnly(ReadOnlyReason)
    /// "Start over? The draft so far is discarded. Your recording is kept."
    case startOver
    /// "Transcribe again? Earlier versions can't be kept because the audio changed." (a document that is not ok).
    case transcribeFresh
}

/// What the screen asks the app to do after an event.
public enum NoteEffect: Hashable, Sendable {
    /// Seek to the time and play; following resumes.
    case seekAndPlay(TimeInterval)
    /// Open Name a speaker.
    case nameSpeaker(String)
    case openVersions
    /// The note's Speakers list (iOS): renames and merges start there.
    case openSpeakers
    /// Open the passage editor.
    case editPassage(UUID)
    case transcribe(TranscriptionIntent)
    case startOver
    /// "Play anyway": the document is acknowledged and the player plays.
    case acknowledgeTrustAndPlay
    /// The held queue's Continue.
    case continueQueue
    /// A dismissed final failure removes its job, so the transcript shows again.
    case clearFailed
    /// Star or unstar the note.
    case toggleStar
    /// Open Rename.
    case rename
    /// Open Set date and time.
    case setDateTime
    /// Open Document info.
    case documentInfo
    /// Share the transcript in `format`.
    case exportTranscript(TranscriptFormat)
    /// Share the note as a Zirmeto document.
    case exportDocument
    /// Share a copy of the original audio.
    case shareAudio
    /// Stop the running job and keep its progress.
    case stop
    case removeFromQueue
    /// Move to Recently Deleted; a running job asks first.
    case moveToTrash
}

/// The Note screen's own state and its event rules (the parts of Android's `NoteViewModel` that do not need the
/// stores): search, auto-follow, the trust chip, dismissed banners, the open dialog, and the read-only gate. Each
/// event returns what the app should do, if anything.
public struct NoteScreenState: Hashable, Sendable {
    public var search: InNoteSearch?
    public var follow = PlaybackFollow()
    public var trustToggled = false
    public var dismissed: Set<String> = []
    public var dialog: NoteDialog?

    /// A screen opened from the Library with `query` starts with the search open and prefilled.
    public init(query: String? = nil) {
        if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { search = InNoteSearch(query: query) }
    }

    /// The screen leaves when its note is gone or in Recently Deleted.
    public static func isGone(_ note: Note?) -> Bool { note?.trashedAt != nil || note == nil }

    // MARK: Changes the read-only gate covers

    /// A speaker header or the suggestion card's name: Name a speaker, unless the transcript is read-only.
    public mutating func speakerTapped(_ speakerID: String, readOnly: ReadOnlyReason?) -> NoteEffect? {
        gated(readOnly, .nameSpeaker(speakerID))
    }

    /// The version chip or Transcript versions.
    public mutating func versionsTapped(readOnly: ReadOnlyReason?) -> NoteEffect? { gated(readOnly, .openVersions) }

    /// The speaker count or Speakers in the menu.
    public mutating func speakersTapped(readOnly: ReadOnlyReason?) -> NoteEffect? { gated(readOnly, .openSpeakers) }

    /// Edit passage.
    public mutating func editPassage(_ segmentID: UUID, readOnly: ReadOnlyReason?) -> NoteEffect? {
        gated(readOnly, .editPassage(segmentID))
    }

    private mutating func gated(_ readOnly: ReadOnlyReason?, _ effect: NoteEffect) -> NoteEffect? {
        if let readOnly {
            dialog = .readOnly(readOnly)
            return nil
        }
        return effect
    }

    // MARK: Playback

    /// A word tap seeks to the word and plays, and following resumes.
    public mutating func wordTapped(_ word: WordRef, in transcript: NoteTranscript) -> NoteEffect? {
        guard let start = transcript.wordStart(word) else { return nil }
        follow.resume()
        return .seekAndPlay(start)
    }

    /// "Play from start of turn".
    public mutating func playTurn(_ turnID: String, in transcript: NoteTranscript) -> NoteEffect? {
        guard let start = transcript.turnStart(turnID) else { return nil }
        follow.resume()
        return .seekAndPlay(start)
    }

    // MARK: Banners

    /// The trust chip shows or hides the trust banner.
    public mutating func toggleTrust() { trustToggled.toggle() }

    /// A banner button (Android `NoteViewModel.bannerAction`): Resume, Try again, Retry and Download again go on with
    /// the job's kind; Start over asks first.
    public mutating func bannerAction(_ action: BannerAction, note: Note, job: Job?) -> NoteEffect? {
        switch action {
        case .resume, .tryAgain, .retry, .downloadAgain: return .transcribe(.enqueue(job?.kind ?? .transcribe))
        case .startOver:
            dialog = .startOver
            return nil
        case .transcribe: return .transcribe(.enqueue(.transcribe))
        case .transcribeAgain: return transcribeAgain(note)
        case .download:
            // A finished note missing speaker models asks for Identify speakers, retaining its words.
            let awaitingConsent = job?.kind == .speakersOnly && job?.state == .needsConsent
            guard (job == nil || awaitingConsent), ReadOnlyReason.of(note, job: job) == nil,
                  !note.transcript.isEmpty, awaitingConsent || note.canDownloadSpeakerAnalysis else { return nil }
            return .transcribe(.enqueue(.speakersOnly))
        case .playAnyway: return .acknowledgeTrustAndPlay
        case .continue: return .continueQueue
        case .open, .openNote, .openSettings, .turnOn, .cancel, .chooseAnother, .record, .import:
            // Not on a Note banner.
            return nil
        }
    }

    /// Transcribe again: refused for a document that cannot take a new version, and asked first for one that becomes a
    /// fresh document.
    public mutating func transcribeAgain(_ note: Note) -> NoteEffect? {
        if note.refusesNewVersion { return nil }
        if TranscribeAgainRule.needsFreshConfirmation(note) {
            dialog = .transcribeFresh
            return nil
        }
        return .transcribe(.newVersion)
    }

    /// Closes `banner` on this screen; a closed final failure removes its job instead, so the note shows as it was.
    public mutating func dismiss(_ banner: BannerSpec, note: Note, job: Job?) -> NoteEffect? {
        if banner.kind == .txFailed, let job, Notices.finalFailure(job, noNewVersion: note.refusesNewVersion) {
            return .clearFailed
        }
        dismissed.insert(banner.id)
        return nil
    }

    // MARK: The note's menu

    /// A row of the note's "…" menu. Speakers and Transcript versions follow the read-only gate as their chips do;
    /// Start over and Transcribe again ask first as their banner buttons do; Resume goes on with the job's kind.
    public mutating func menu(_ action: NoteMenuAction, note: Note, job: Job?, readOnly: ReadOnlyReason?) -> NoteEffect? {
        switch action {
        case .toggleStar: return .toggleStar
        case .speakers: return speakersTapped(readOnly: readOnly)
        case .versions: return versionsTapped(readOnly: readOnly)
        case .rename: return .rename
        case .setDateTime: return .setDateTime
        case .documentInfo: return .documentInfo
        case .exportTranscript(let format): return .exportTranscript(format)
        case .exportDocument: return .exportDocument
        case .shareAudio: return .shareAudio
        case .transcribe: return .transcribe(.enqueue(.transcribe))
        case .transcribeAgain: return transcribeAgain(note)
        case .stop: return .stop
        case .removeFromQueue: return .removeFromQueue
        case .resume: return .transcribe(.enqueue(job?.kind ?? .transcribe))
        case .startOver: return bannerAction(.startOver, note: note, job: job)
        case .moveToTrash: return .moveToTrash
        }
    }

    // MARK: Dialogs

    /// The dialog's confirming button.
    public mutating func confirmDialog() -> NoteEffect? {
        defer { dialog = nil }
        switch dialog {
        case .startOver?: return .startOver
        case .transcribeFresh?: return .transcribe(.newVersion)
        case .readOnly?, nil: return nil
        }
    }

    public mutating func dismissDialog() { dialog = nil }

    // MARK: Search

    public mutating func openSearch() { if search == nil { search = InNoteSearch() } }
    public mutating func closeSearch() { search = nil }
}
