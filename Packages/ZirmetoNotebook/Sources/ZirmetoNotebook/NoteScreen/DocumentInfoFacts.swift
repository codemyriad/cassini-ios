import Foundation
import ZirmetoCore

/// The Document info sheet (Android `InfoUi`): the note's facts, then the shown transcript's. Nil values hide their row.
public struct DocumentInfoFacts: Hashable, Sendable {
    public var trust: DocumentTrust?
    public var title: String
    public var createdAt: Date
    public var meetingTime: MeetingTime = .unknown
    public var duration: TimeInterval
    public var versions: Int
    public var speakers: Int
    /// The shown transcript's language as stored; nil when it is not known (`TranscriptLanguage.known`).
    public var language: String?
    /// "Transcribed on this device in 2 min · 11× realtime": the analyzer's time and the audio over it.
    public var processingMs: Int64?
    public var realtimeFactor: Double?
    public var model: String?
    public var transcriptStyle: TranscriptStyle?
    /// Speakers told apart on this device, or all words shown as one voice; nil without a record of the run.
    public var speakersToldApart: Bool?
    /// Speakers the run named automatically from a saved voice (`x-speakerIdentification.autoApplied`, as Android
    /// reads it); 0 without that record.
    public var namesFromVoices: Int
    public var resumedFromMs: Int64?
    public var fileBytes: Int64?
    /// The imported document's meeting id (`meeting.id`), after the file size as on Android.
    public var meetingID: String?
    /// The app that wrote an imported document.
    public var vendor: String?
    /// Why a damaged document's transcript could not be read.
    public var readError: String?

    /// The facts of `note`, with the record of the run that made its transcript (nil when it is not the run's), the
    /// size of its audio file and the names of the speech models by provenance model string
    /// (`ModelCatalog.speechModelNames`).
    public static func of(_ note: Note, provenance: TranscriptProvenance?, fileBytes: Int64?,
                          speechModels: [String: String]) -> DocumentInfoFacts {
        let speakers = Set(note.transcript.compactMap(\.speakerID).map { Data($0.utf8) })
        let processing = provenance.flatMap { $0.inferenceMs > 0 ? $0.inferenceMs : nil }
        let readError: String? = switch note.document?.state {
        case .unreadable?, .invalidMetadata?:
            note.document.flatMap { info in info.warnings.isEmpty ? nil : info.warnings.joined(separator: "\n") }
        default: nil
        }
        let style: TranscriptStyle?
        if let selected = note.selectedVersionID {
            style = note.versions?.first { $0.id == selected }?.writingDown?.transcriptStyle
        } else {
            style = note.recordingDetails?.writingDown?.transcriptStyle
        }
        return DocumentInfoFacts(
            trust: DocumentTrust.of(note), title: note.title, createdAt: note.createdAt, meetingTime: note.meetingTime, duration: note.duration,
            versions: note.versionCount, speakers: speakers.count,
            language: TranscriptLanguage.known(note.language),
            processingMs: processing,
            realtimeFactor: processing.map { note.duration * 1000 / Double($0) },
            model: provenance.map { modelName($0, speechModels: speechModels) },
            transcriptStyle: style,
            speakersToldApart: provenance.map { $0.speakerDiarization != nil },
            namesFromVoices: provenance?.speakerIdentification?.autoApplied ?? 0,
            resumedFromMs: provenance.flatMap { $0.resumedFromMs > 0 ? $0.resumedFromMs : nil },
            fileBytes: fileBytes, meetingID: note.document?.meetingID, vendor: note.document?.vendor, readError: readError)
    }

    /// The name Document info shows for a run's model: its `model`'s name in `speechModels` (Parakeet Ultra), else
    /// the name of its engine (Apple Speech, whose model string carries the locale, and anything this app does not know).
    public static func modelName(_ provenance: TranscriptProvenance, speechModels: [String: String]) -> String {
        provenance.model.flatMap { speechModels[$0] } ?? modelName(provenance.engine)
    }

    /// The name Document info shows for a provenance engine id: Apple's on-device speech model for this app's engine,
    /// and the id as it is for an engine this app does not know.
    public static func modelName(_ engine: String) -> String {
        engine == TranscriptProvenance.appleSpeech ? appleSpeechName : engine
    }

    public static let appleSpeechName = "Apple SpeechTranscriber"
}
