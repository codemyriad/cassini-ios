import SwiftUI
import ZirmetoEngine
import ZirmetoNotebook

/// Builds `ModelGuideFacts` from live local app state with disk remaining-byte checks off the main actor.
@MainActor
enum ModelGuideFactsLoader {
    struct RemainingSnapshot: Sendable {
        var parakeet: Int64
        var cohere: Int64
        var speakers: Int64
        var voices: Int64
        var semanticSearch: Int64
    }

    nonisolated static func readRemaining(in root: URL) async -> RemainingSnapshot {
        await Task.detached(priority: .utility) {
            RemainingSnapshot(
                parakeet: ModelCatalog.parakeet.remainingDownloadBytes(in: root),
                cohere: ModelCatalog.cohereNano.remainingDownloadBytes(in: root),
                speakers: ModelCatalog.diarization.remainingDownloadBytes(in: root),
                voices: ModelCatalog.voiceprint.remainingDownloadBytes(in: root),
                semanticSearch: ModelCatalog.semanticSearch.remainingDownloadBytes(in: root)
            )
        }.value
    }

    static func build(
        ports: SettingsAdapter,
        settings: SettingsStore,
        processing: ProcessingStore,
        library: LibraryStore,
        remaining: RemainingSnapshot,
        hasPendingRecordingOverride: Bool? = nil
    ) -> ModelGuideFacts {
        let speech = ports.speechModels
        let whistleAvailable = speech?.whistleAvailable ?? false
        let displayRecognizer = speech?.displayRecognizer ?? ports.recognizer
        let parakeetCapable = speech?.parakeetCapable ?? (ports.recognizer == .parakeet)
        let cohereCapable = speech?.cohereCapable ?? false

        let statuses = ports.modelStatuses
        let parakeetDownloadingPercent: Int? = {
            if case .downloading(let fraction) = statuses[.speech] {
                return Int((min(max(fraction ?? 0, 0), 1) * 100).rounded(.down))
            }
            return nil
        }()
        let parakeetInstallation: ParakeetInstallation = {
            if let speech { return speech.installation }
            return statuses[.speech] == .ready ? .verified : .missing
        }()
        let parakeetRunnable = speech?.canChooseParakeet ?? (statuses[.speech] == .ready)
        let parakeetState = ModelGuideFacts.speechState(
            installation: parakeetInstallation,
            runnable: parakeetRunnable,
            selected: displayRecognizer == .parakeet,
            downloadingPercent: parakeetDownloadingPercent,
            remainingBytes: remaining.parakeet
        )

        let cohereDownloadingPercent: Int? = {
            if let speech, case .downloading(let pct) = speech.cohereInstallState { return pct }
            return nil
        }()
        let cohereState = ModelGuideFacts.speechState(
            installation: speech?.cohereInstallation ?? .missing,
            runnable: speech?.cohereRunnable ?? false,
            selected: displayRecognizer == .cohereNano,
            downloadingPercent: cohereDownloadingPercent,
            remainingBytes: remaining.cohere
        )

        let speakersStatus = statuses[.speakers]
        let voicesStatus = statuses[.voices]
        let speakersState = ModelGuideFacts.partState(status: speakersStatus, remainingBytes: remaining.speakers)
        let voicesState = ModelGuideFacts.voiceRecognitionState(
            speakersStatus: speakersStatus,
            voicesStatus: voicesStatus,
            identifySpeakersEnabled: settings.identifySpeakers,
            remainingBytes: remaining.voices
        )

        let semanticStore = ports.semanticSearchModels
        let semanticState: ModelGuideInstallState = {
            guard let semanticStore else {
                return .notDownloaded(remainingBytes: remaining.semanticSearch)
            }
            switch semanticStore.installState {
            case .downloading(let pct):
                return .downloading(percent: pct)
            case .verifying:
                return .downloading(percent: 100)
            case .idle, .failed:
                return semanticStore.isInstalled
                    ? .downloaded
                    : .notDownloaded(remainingBytes: remaining.semanticSearch)
            }
        }()

        let hasPendingRecording: Bool
        if let override = hasPendingRecordingOverride {
            hasPendingRecording = override
        } else if !processing.state.jobs.isEmpty {
            hasPendingRecording = true
        } else {
            hasPendingRecording = library.notes.contains { note in
                note.trashedAt == nil && !note.audioFilename.isEmpty && note.transcriptPreview == nil
            }
        }

        return ModelGuideFacts(
            whistleAvailable: whistleAvailable,
            whistleSelected: whistleAvailable && displayRecognizer == .whistle,
            parakeetCapable: parakeetCapable,
            parakeetState: parakeetState,
            cohereCapable: cohereCapable,
            cohereState: cohereState,
            appleSpeechAvailable: ports.platform.appleSpeech,
            speakersSupported: true,
            speakersState: speakersState,
            savedVoicesSupported: true,
            voicesState: voicesState,
            semanticSearchOffered: semanticStore != nil,
            semanticSearchState: semanticState,
            optionalTitleRefinementOffered: false,
            hasPendingRecording: hasPendingRecording
        )
    }
}

/// Offline model guide ("What can I download?"), reachable from Settings › Transcription and the model download screen.
/// Reads only bundled and local device state; never fetches, switches models, changes settings or starts downloads.
struct ModelGuideView: View {
    var hasPendingRecordingOverride: Bool? = nil
    let onOpenFileDetails: () -> Void

    @Environment(SettingsAdapter.self) private var ports
    @Environment(SettingsStore.self) private var settings
    @Environment(ProcessingStore.self) private var processing
    @Environment(LibraryStore.self) private var library
    @Environment(\.modelRoot) private var modelRoot
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var typeSize

    @State private var remaining: ModelGuideFactsLoader.RemainingSnapshot?

    private var facts: ModelGuideFacts {
        let snapshot = remaining ?? .init(
            parakeet: ModelCatalog.parakeetBytes,
            cohere: ModelCatalog.cohereNanoBytes,
            speakers: ModelCatalog.speakerBytes,
            voices: ModelCatalog.voiceprintBytes,
            semanticSearch: ModelCatalog.semanticSearchBytes
        )
        return ModelGuideFactsLoader.build(
            ports: ports,
            settings: settings,
            processing: processing,
            library: library,
            remaining: snapshot,
            hasPendingRecordingOverride: hasPendingRecordingOverride
        )
    }

    var body: some View {
        let plan = ModelGuidePlan.build(facts: facts)
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                ForEach(plan.sections) { section in
                    sectionView(section)
                }
                Button(action: onOpenFileDetails) {
                    HStack(spacing: 8) {
                        Text(ModelGuideCopy.details)
                            .font(.body.weight(.medium))
                            .foregroundStyle(Color.accentInk)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.forward")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity, minHeight: HitTarget.minimum, alignment: .leading)
                    .cardBackground(radius: 18)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(.isLink)
                .accessibilityIdentifier("modelGuideFileDetails")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .readableWidth()
        }
        .background(Color.paper)
        .navigationTitle(ModelGuideCopy.title)
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("modelGuideScroll")
        .task {
            remaining = await ModelGuideFactsLoader.readRemaining(in: modelRoot)
        }
    }

    @ViewBuilder
    private func sectionView(_ section: ModelGuideSection) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(heading(for: section.id))
                .font(.headline)
                .foregroundStyle(Color.ink)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("modelGuideSection-\(section.id.rawValue)")

            VStack(alignment: .leading, spacing: 12) {
                switch section.id {
                case .nano:
                    bodyText(ModelGuideCopy.nano)
                    ForEach(section.entries) { entry in
                        modelRow(entry)
                    }
                    if section.showsNanoTradeoff {
                        footnoteText(CohereNanoCopy.tradeoffNote)
                            .accessibilityIdentifier("modelGuideNanoTradeoff")
                    }

                case .ready:
                    if section.showsWhistleIncludedLine {
                        bodyText(ModelGuideCopy.whistle)
                    }
                    ForEach(section.entries) { entry in
                        modelRow(entry)
                    }

                case .speech:
                    ForEach(Array(section.entries.enumerated()), id: \.element.id) { index, entry in
                        if index > 0 { Divider() }
                        VStack(alignment: .leading, spacing: 6) {
                            modelRow(entry)
                            if entry.includesParakeetDescription {
                                bodyText(ModelGuideCopy.parakeet)
                            }
                            if entry.includesLanguages, let languages = languageList(for: entry.subject) {
                                footnoteText(languages)
                                    .accessibilityIdentifier("modelGuideLanguages-\(entry.subject.rawValue)")
                            }
                        }
                    }

                case .speakers:
                    bodyText(ModelGuideCopy.tellSpeakersApartDescription)
                    if let tellApart = section.entries.first(where: { $0.subject == .tellSpeakersApart }) {
                        modelRow(tellApart)
                    }
                    if section.showsSavedVoicesExplanation {
                        Divider()
                        bodyText(ModelGuideCopy.voices)
                        if let voices = section.entries.first(where: { $0.subject == .recogniseVoices }) {
                            modelRow(voices)
                        }
                    }

                case .search:
                    bodyText(ModelGuideCopy.words)
                    if section.showsSemanticSearchExplanation {
                        Divider()
                        bodyText(ModelGuideCopy.search)
                        ForEach(section.entries) { entry in
                            modelRow(entry)
                        }
                    }

                case .titles:
                    bodyText(ModelGuideCopy.draft)
                    if section.showsTitleRefinement {
                        bodyText(ModelGuideCopy.refine)
                    }

                case .wifi:
                    bodyText(ModelGuideCopy.wait)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardBackground(radius: 18)
        }
    }

    @ViewBuilder
    private func modelRow(_ entry: ModelGuideModelEntry) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        VStack(alignment: .leading, spacing: 4) {
            layout {
                Text(subjectTitle(entry.subject))
                    .font(.body.weight(.medium))
                    .foregroundStyle(Color.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(statusLabel(entry.status))
                    .font(.subheadline)
                    .foregroundStyle(statusColor(entry.status))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let remainingBytes = entry.status.remainingBytes, remainingBytes > 0 {
                Text(ModelGuideCopy.remaining.replacingOccurrences(
                    of: "{size}",
                    with: SizeCopy.text(remainingBytes, locale: locale)
                ))
                .font(.footnote)
                .foregroundStyle(Color.muted)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("modelGuideRow-\(entry.subject.rawValue)")
    }

    private func bodyText(_ text: String) -> some View {
        Text(text)
            .font(.body)
            .foregroundStyle(Color.ink)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func footnoteText(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(Color.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func heading(for section: ModelGuideSectionID) -> String {
        switch section {
        case .nano: ModelGuideCopy.nanoQuestion
        case .ready: ModelGuideCopy.readyQuestion
        case .speech: ModelGuideCopy.speechQuestion
        case .speakers: ModelGuideCopy.speakersQuestion
        case .search: ModelGuideCopy.searchQuestion
        case .titles: ModelGuideCopy.titlesQuestion
        case .wifi: ModelGuideCopy.wifiQuestion
        }
    }

    private func subjectTitle(_ subject: ModelGuideSubject) -> String {
        switch subject {
        case .whistle: SettingsPhase2Copy.whistle
        case .parakeet: SettingsPhase2Copy.parakeet
        case .cohereNano: CohereNanoCopy.name
        case .tellSpeakersApart: SettingsPhase2Copy.tellApart
        case .recogniseVoices: SettingsPhase2Copy.recognise
        case .semanticSearch: SemanticSearchCopy.name
        case .sileroVad: "Silero VAD"
        case .appleSpeech: ModelPart.speech.settingsLabel
        }
    }

    private func languageList(for subject: ModelGuideSubject) -> String? {
        switch subject {
        case .whistle: ModelGuideCopy.whistleLanguages
        case .parakeet: ModelGuideCopy.parakeetLanguages
        case .cohereNano: ModelGuideCopy.nanoLanguages
        default: nil
        }
    }

    private func statusLabel(_ status: ModelGuideInstallState) -> String {
        switch status {
        case .included: ModelGuideCopy.included
        case .inUse: ModelGuideCopy.statusInUse
        case .downloaded: ModelGuideCopy.statusDownloaded
        case .downloading(let percent):
            ModelGuideCopy.statusDownloading.replacingOccurrences(of: "{percent}", with: String(percent))
        case .notDownloaded: ModelGuideCopy.statusNotDownloaded
        case .needsTellApart: ModelGuideCopy.statusNeedsTellApart
        case .offUntilTellApart: ModelGuideCopy.statusOffUntilTellApart
        }
    }

    private func statusColor(_ status: ModelGuideInstallState) -> Color {
        switch status {
        case .included, .inUse, .downloaded: Tone.ok.color
        case .downloading: Tone.info.color
        case .notDownloaded, .needsTellApart, .offUntilTellApart: Color.muted
        }
    }
}
