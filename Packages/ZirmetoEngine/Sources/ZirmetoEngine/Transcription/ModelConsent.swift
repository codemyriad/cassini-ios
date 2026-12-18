import Foundation
import ZirmetoNotebook

/// Whether a job can proceed with local models or recorded consent. Admission never grants download permission.
public struct ModelConsent: Sendable {
    public let allows: @MainActor @Sendable (_ kind: JobKind, _ language: String) async -> Bool

    public let unavailability: @MainActor @Sendable (_ kind: JobKind, _ language: String) async -> JobFailure?

    public init(unavailability: @escaping @MainActor @Sendable (JobKind, String) async -> JobFailure? = { _, _ in nil },
                _ allows: @escaping @MainActor @Sendable (_ kind: JobKind, _ language: String) async -> Bool) {
        self.allows = allows; self.unavailability = unavailability
    }

    /// Cohere uses only its own local assets. Other speech jobs keep Android's recorded consent or installed
    /// Parakeet rule, plus locally available Apple Speech or bundled Whistle when selected. Speakers keep their
    /// own consent. Unavailable hardware and locales are refused before queue admission.
    @MainActor public static func recorded(settings: SettingsStore, speech: any Transcribing,
                                           speakers: any SpeakerAnalyzing,
                                           parakeetReady: @escaping @Sendable () -> Bool) -> ModelConsent {
        ModelConsent(unavailability: { kind, language in
            guard kind != .speakersOnly else { return nil }
            if speech.recognizer == .cohereNano { return await cohereUnavailable(speech, language) }
            return await speech.unavailability(locale: Locale(identifier: language))
        }) { kind, language in
            switch kind {
            case .transcribe, .transcribeAgain:
                let recognizer = speech.recognizer
                if recognizer == .cohereNano { return await cohereUnavailable(speech, language) == nil }
                if settings.modelsConsentAt != nil || parakeetReady() { return true }
                guard recognizer == .appleSpeech || recognizer == .whistle else { return false }
                let status = await speech.assetStatus(locale: Locale(identifier: language))
                return status == .ready
            case .speakersOnly:
                if settings.speakerModelsConsentAt != nil { return true }
                return await speakers.modelStatus() == .ready
            }
        }
    }

    /// A pinned job can outlive its Cohere installation. Only the dedicated Settings row installs Cohere,
    /// so refuse a missing model before the general speech download prompt can offer an unrelated install.
    private static func cohereUnavailable(_ speech: any Transcribing, _ language: String) async -> JobFailure? {
        guard let cohere = try? speech.forJob(recognizer: SpeechRecognizer.cohereNano.rawValue) else { return .model }
        let availability = await cohere.availability(locale: Locale(identifier: language))
        if let failure = availability.failure { return failure }
        return availability.assets == .ready ? nil : .model
    }

    public static let always = ModelConsent { _, _ in true }
}
