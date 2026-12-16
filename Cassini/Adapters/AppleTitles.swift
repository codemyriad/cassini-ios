import Foundation
import Observation
import Synchronization
import CassiniEngine
import CassiniNotebook
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Runs `AppleTitleRefiner` while Cassini is open and neither records nor transcribes: after each transcription, and
/// when the app comes back for the ones that ended in the background (iOS limits its model there).
@MainActor final class AppleTitles {
    private let refiner: AppleTitleRefiner
    private let facts = Facts()
    private let processing: ProcessingStore
    private let ready: @MainActor () async -> Void

    /// Nil without a model (an iOS before 26) or a library. `ready` returns once the launch has loaded the notes.
    init?(model: AppleTitleModel?, notes: NoteStore?, processing: ProcessingStore, recording: RecordingController,
          ready: @escaping @MainActor () async -> Void) {
        guard let model, let notes else { return nil }
        self.processing = processing
        self.ready = ready
        refiner = AppleTitleRefiner(notes: notes, model: model) { [facts] in facts.isIdle }
        recording.observe { [weak self] state in self?.update { $0.isRecording = state.inProgress } }
        followQueue()
    }

    /// Cassini came to the screen, or went to the background.
    func setOpen(_ isOpen: Bool) { update { $0.isOpen = isOpen } }

    private func followQueue() {
        let isTranscribing = withObservationTracking { processing.state.running != nil } onChange: { [weak self] in
            Task { @MainActor in self?.followQueue() }
        }
        update { $0.isTranscribing = isTranscribing }
    }

    private func update(_ change: (inout Facts.Values) -> Void) {
        guard facts.change(change) else { return }
        Task { [refiner, ready] in
            await ready()
            await refiner.conditionsChanged()
        }
    }

    /// Read by the refiner off the main actor.
    private final class Facts: Sendable {
        struct Values: Equatable {
            var isOpen = false, isRecording = false, isTranscribing = false
        }

        private let values = Mutex(Values())

        var isIdle: Bool {
            values.withLock { $0 == Values(isOpen: true) } && ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
        }

        /// Whether `change` changed anything.
        func change(_ change: (inout Values) -> Void) -> Bool {
            values.withLock { values in
                let before = values
                change(&values)
                return values != before
            }
        }
    }
}

extension AppleTitleModel {
    /// `SystemLanguageModel.default` on iOS 26 and later; nil below, or when built without its SDK. It is part of Apple
    /// Intelligence: Cassini downloads nothing for it, asks for no download and never uses a cloud model instead.
    static var system: AppleTitleModel? {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            return AppleTitleModel(
                availability: { Availability(SystemLanguageModel.default.availability) },
                supports: { SystemLanguageModel.default.supportsLocale($0) },
                generate: { prompt in
                    let session = LanguageModelSession(model: .default)
                    // The same words give the same title, and a title needs no more.
                    let options = GenerationOptions(sampling: .greedy, maximumResponseTokens: 32)
                    do {
                        return try await session.respond(to: prompt, options: options).content
                    } catch let error as LanguageModelSession.GenerationError {
                        switch error {
                        case .rateLimited, .assetsUnavailable, .concurrentRequests: throw TryLater()
                        default: throw error // A refusal, the guardrails, the language or the length.
                        }
                    }
                })
        }
        #endif
        return nil
    }
}

#if canImport(FoundationModels)
@available(iOS 26.0, *)
extension AppleTitleModel.Availability {
    init(_ system: SystemLanguageModel.Availability) {
        switch system {
        case .available: self = .available
        case .unavailable(.deviceNotEligible): self = .deviceNotEligible
        case .unavailable(.appleIntelligenceNotEnabled): self = .notEnabled
        case .unavailable(.modelNotReady): self = .notReady
        default: self = .unavailable
        }
    }
}
#endif
