import Foundation

/// Who a note's title belongs to (D123). Persisted by raw value, the cross-app `titleSource`: never rename one.
public enum NoteTitleSource: String, Codable, Hashable, Sendable {
    /// Typed by the person, or received with an imported or restored file. Never replaced.
    case user
    /// Zirmeto's own: the dated default, or a title generated on this device.
    case meetingWindow = "meeting-window"
}

/// The stage that generated a `.meetingWindow` title (D123); none for the dated default.
public enum NoteTitleGeneration: String, Codable, Hashable, Sendable {
    /// The recurring-topic draft made from the words alone (`RecurringTopicTitle`).
    case instant
    /// Refined by an optional model the person downloaded.
    case refined
}

extension Note {
    /// The person's title. It stays until they change it again.
    public mutating func rename(to title: String) {
        self.title = title; titleSource = .user; titleGeneration = nil
    }

    /// The recording's title field: the dated default stays Zirmeto's, anything else is the person's.
    public mutating func setRecordingTitle(_ title: String, defaultTitle: String) {
        rename(to: title)
        if title == defaultTitle { titleSource = .meetingWindow }
    }

    /// Takes the draft of a finished transcription. Only the dated default accepts one, so transcribing again keeps
    /// the title the Library already shows.
    public mutating func applyDraftTitle(_ draft: String?) {
        guard titleSource == .meetingWindow, titleGeneration == nil, let draft = NoteTitles.fit(draft) else { return }
        title = draft; titleGeneration = .instant
    }

    /// Takes a refined title in place of the dated default, a draft or an earlier refinement.
    public mutating func applyRefinedTitle(_ refined: String?) {
        guard titleSource == .meetingWindow, let refined = NoteTitles.fit(refined) else { return }
        title = refined; titleGeneration = .refined
    }
}
