import Foundation
import Observation
import CassiniEngine
import CassiniInference
import CassiniNotebook

/// `SettingsPorts` over the app's stores. Its properties read observable stores, so the Settings screen follows them.
@MainActor @Observable final class SettingsAdapter: SettingsPorts {
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored private let library: LibraryStore
    @ObservationIgnored private let voicesStore: VoicesStore
    @ObservationIgnored private let processing: ProcessingStore
    @ObservationIgnored private let notices: NoticeCenter
    @ObservationIgnored private let transcriber: any Transcribing
    @ObservationIgnored let platform: PlatformFacts
    @ObservationIgnored private let modelsRoot: URL
    @ObservationIgnored private let verifier: ModelVerifier

    init(settings: SettingsStore, library: LibraryStore, voices: VoicesStore, processing: ProcessingStore,
         notices: NoticeCenter, transcriber: any Transcribing, platform: PlatformFacts,
         modelsRoot: URL = ModelCatalog.defaultRoot, verifier: ModelVerifier = .shared,
         defaults: UserDefaults = .standard) {
        self.settings = settings; self.library = library; self.voicesStore = voices; self.processing = processing
        self.notices = notices; self.transcriber = transcriber; self.platform = platform
        self.modelsRoot = modelsRoot; self.verifier = verifier; self.defaults = defaults
    }

    /// The stored status of each part, with the standalone install and the running job's model download over it.
    var speechModels: SpeechModelsStore? { processing.speechModels }
    var modelStatuses: [ModelPart: ModelPartStatus] {
        var statuses = processing.models.statuses
        if let speechModels, speechModels.parakeetCapable {
            if speechModels.installation == .checking { statuses[.speech] = .checking }
            if speechModels.installation == .unavailable { statuses[.speech] = .failed(.fileCheckFailed) }
        }
        return statuses
    }

    func consented(to part: ModelPart) -> Bool {
        part == .speech ? settings.downloadsAllowed : settings.speakerDownloadsAllowed
    }

    func size(of part: ModelPart) -> ModelSize { ModelRows.size(of: part, recognizer: recognizer, platform: platform) }

    func refreshModels() async {
        speechModels?.refresh()
        await speechModels?.settleVerification()
        // Model rows must read the newly verified files before Settings publishes its loaded marker.
        await processing.models.refresh()
    }

    func speechLanguages() async -> [SpeechLanguage] { await transcriber.speechLanguages() }

    var recognizer: SpeechRecognizer { speechModels?.parakeetCapable == true ? .parakeet : transcriber.recognizer }

    var voices: Int { voicesStore.savedVoices.count }
    var trash: Int { library.notes.count { $0.trashedAt != nil } }
    var notes: [Note] { library.notes }

    /// The notification permission as `NoticeCenter` last read it, so Settings and the banners agree.
    var notificationsOff: Bool { notices.facts.notificationsOff }
    func refreshNotices() async { await notices.refresh() }

    var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }

    func canRemove(_ part: ModelPart) -> Bool {
        guard !processing.models.isInstalling, processing.state.running == nil else { return false }
        switch part {
        case .speech:
            if let speechModels {
                return speechModels.parakeetCapable && speechModels.installation == .verified && modelStatuses[.speech] == .ready
            }
            return recognizer == .parakeet && modelStatuses[.speech] == .ready
        case .speakers:
            return modelStatuses[.speakers] == .ready
        case .voices:
            return false
        }
    }

    func removeModel(_ part: ModelPart) async throws -> Bool {
        guard canRemove(part) else { return false }
        switch part {
        case .speech:
            let fellBackToWhistle: Bool
            if let speechModels {
                fellBackToWhistle = try await speechModels.removeParakeet(verifier: verifier)
            } else {
                try await ModelRepository.removePart(.speech, in: modelsRoot, verifier: verifier)
                fellBackToWhistle = false
            }
            settings.modelsConsentAt = nil
            await processing.models.refresh()
            return fellBackToWhistle
        case .speakers:
            try await ModelRepository.removePart(.speakers, in: modelsRoot, verifier: verifier)
            settings.speakerModelsConsentAt = nil
            await processing.models.refresh()
            return false
        case .voices:
            return false
        }
    }
}
