import Foundation
import Observation
import Synchronization
import os
import CassiniEngine
import CassiniNotebook
import CassiniWhistle

/// D78's live model choice and two suggestion placements. Hashing stays off the UI and cooperative executors.
@MainActor @Observable final class SpeechModelsStore {
    private struct Selection: Sendable {
        var installation: ParakeetInstallation = .missing
        var preference: SpeechModelPreference = .automatic
    }
    private enum Key {
        static let preference = "speech.modelPreference"
        static let suggestion = "speech.parakeetSuggestion"
        static let announced = "speech.parakeetDefaultAnnounced"
    }
    nonisolated private let selection = Mutex(Selection())
    nonisolated private let whistle: Mutex<WhistleCapability>
    nonisolated let parakeetCapable: Bool
    nonisolated private let platform: PlatformFacts
    nonisolated private let physicalMemory: UInt64
    nonisolated private let availableMemory: @Sendable () -> Int64?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let root: URL
    @ObservationIgnored private let storage: any StorageProbe
    nonisolated private let installed: @Sendable () -> Bool
    nonisolated private let verified: @Sendable () -> Bool
    @ObservationIgnored private let verify: @Sendable () throws -> Bool
    @ObservationIgnored private let verifyBundle: @Sendable () async -> Bool
    @ObservationIgnored private var verificationTask: Task<Void, Never>?
    @ObservationIgnored private var speechInstalling = false
    @ObservationIgnored private var installationRevision = 0
    @ObservationIgnored var onChange: @MainActor () -> Void = {}
    @ObservationIgnored var onDownload: @MainActor () -> Void = {}
    private(set) var whistleAvailable: Bool
    private(set) var installation: ParakeetInstallation = .missing
    private(set) var suggestion: ParakeetSuggestionState
    private(set) var promotionVisible = false
    private var afterWhistleVisible = false
    private(set) var preference: SpeechModelPreference

    init(root: URL, defaults: UserDefaults, storage: any StorageProbe, whistle: WhistleCapability,
         parakeetLinked: Bool, platform: PlatformFacts, physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory,
         availableMemory: @escaping @Sendable () -> Int64? = { let n = os_proc_available_memory(); return n > 0 ? Int64(n) : nil },
         installed: (@Sendable () -> Bool)? = nil, verified: (@Sendable () -> Bool)? = nil,
         verify: (@Sendable () throws -> Bool)? = nil,
         verifyBundle: @escaping @Sendable () async -> Bool = { await WhistleRuntime.verifyBundle() }) {
        self.verifyBundle = verifyBundle
        whistleAvailable = whistle.available
        self.root = root; self.defaults = defaults; self.storage = storage; self.whistle = Mutex(whistle)
        self.physicalMemory = physicalMemory; self.availableMemory = availableMemory; self.platform = platform
        parakeetCapable = parakeetLinked && SpeechCapability.parakeetCapable(physicalMemory: physicalMemory)
        self.installed = installed ?? { ModelCatalog.parakeet.ready(in: root) }
        self.verified = verified ?? { ModelVerifier.shared.isChecked(ModelCatalog.parakeet, in: root) }
        self.verify = verify ?? { try ModelVerifier.shared.verify(ModelCatalog.parakeet, in: root) }
        preference = defaults.string(forKey: Key.preference).flatMap(SpeechModelPreference.init(rawValue:)) ?? .automatic
        if defaults.string(forKey: Key.preference) == nil && defaults.bool(forKey: InternalWhistle.preference) {
            preference = .whistle // Preserve the earlier beta's explicit opt-in, not its off-by-default state.
        }
        suggestion = defaults.data(forKey: Key.suggestion).flatMap { try? JSONDecoder().decode(ParakeetSuggestionState.self, from: $0) } ?? .init()
        let initial = preference
        selection.withLock { $0.preference = initial }
    }

    nonisolated var whistleCapability: WhistleCapability { whistle.withLock { $0 } }
    func verifyBundledSpeech() async {
        let verified = await verifyBundle()
        whistle.withLock { $0.bundleVerified = verified }
        whistleAvailable = whistleCapability.available
        let recognizer = displayRecognizer.rawValue
        Logger(subsystem: "io.codemyriad.cassini", category: "WhistleBundle")
            .notice("Speech selection after bundle verification; verified=\(verified, privacy: .public) physicalMemory=\(self.physicalMemory, privacy: .public) recognizer=\(recognizer, privacy: .public)")
        onChange()
    }

    /// Rendering reads published installation facts, never file existence or free space.
    private var displayPolicy: SpeechModelPolicy {
        SpeechModelPolicy(whistleAvailable: whistleAvailable, parakeetLinked: parakeetCapable,
            physicalMemory: physicalMemory, availableMemory: availableMemory(), parakeetInstallation: installation,
            availableDiskBytes: 0, downloadPlan: ModelPlan([]))
    }

    var displayRecognizer: SpeechRecognizer { displayPolicy.recognizer(preference: preference, platform: platform) ?? .appleSpeech }
    var canChooseParakeet: Bool { installation == .verified && displayPolicy.parakeetRunnable }

    var policy: SpeechModelPolicy {
        SpeechModelPolicy(whistleAvailable: whistle.withLock { $0.available }, parakeetLinked: parakeetCapable,
            physicalMemory: physicalMemory, availableMemory: availableMemory(), parakeetInstallation: effectiveInstallation(installation),
            availableDiskBytes: storage.availableBytes(at: root), downloadPlan: ModelPlan.of(root: root))
    }

    nonisolated func selectedRecognizer() -> SpeechRecognizer {
        var current = selection.withLock { $0 }
        current.installation = effectiveInstallation(current.installation)
        let facts = SpeechModelPolicy(whistleAvailable: whistle.withLock { $0.available }, parakeetLinked: parakeetCapable,
            physicalMemory: physicalMemory, availableMemory: availableMemory(), parakeetInstallation: current.installation,
            availableDiskBytes: 0, downloadPlan: ModelPlan([]))
        // Apple remains a candidate whose adapter checks live hardware/locale eligibility before queue admission. Where
        // nothing can run, the Apple identity reaches the unavailable candidate, which refuses the job.
        return facts.recognizer(preference: current.preference, platform: platform) ?? .appleSpeech
    }

    nonisolated private func effectiveInstallation(_ published: ParakeetInstallation) -> ParakeetInstallation {
        if installed() && verified() { return .verified }
        return published == .verified ? .missing : published
    }

    func choose(_ recognizer: SpeechRecognizer) {
        guard recognizer == .whistle && whistle.withLock({ $0.available }) || recognizer == .parakeet && canChooseParakeet else { return }
        preference = recognizer == .whistle ? .whistle : .parakeet
        defaults.set(preference.rawValue, forKey: Key.preference)
        let value = preference
        selection.withLock { $0.preference = value }
        updatePromotion()
    }

    /// Removes the downloaded Parakeet Ultra files off-main, resets an explicit Parakeet preference, and publishes
    /// `.missing`. Returns `true` only when Parakeet was in use and Whistle is supported on this device (`D117`, `D85`).
    @discardableResult
    func removeParakeet(verifier: ModelVerifier = .shared,
                        remove: (@Sendable (URL, ModelVerifier) async throws -> Void)? = nil) async throws -> Bool {
        let wasInUse = displayRecognizer == .parakeet
        installationRevision += 1
        if let remove {
            try await remove(root, verifier)
        } else {
            try await ModelRepository.removePart(.speech, in: root, verifier: verifier)
        }
        if preference == .parakeet {
            preference = .automatic
            defaults.set(preference.rawValue, forKey: Key.preference)
            selection.withLock { $0.preference = .automatic }
        }
        publish(.missing)
        return wasInUse && whistleAvailable
    }

    func shows(_ placement: ParakeetSuggestionPlacement) -> Bool {
        if placement == .afterWhistle && afterWhistleVisible {
            return !suggestion.dismissed && policy.canSuggestParakeet
        }
        return suggestion.shows(placement, policy: policy)
    }
    func markAfterWhistleShown() {
        afterWhistleVisible = true
        suggestion.markAfterWhistlePresented()
        saveSuggestion()
    }
    func hideAfterWhistle() { afterWhistleVisible = false }
    func dismissSuggestion() {
        suggestion.dismiss()
        saveSuggestion()
    }
    func requestDownload() { if policy.canSuggestParakeet { onDownload() } }
    func markPromotionShown() { defaults.set(true, forKey: Key.announced) }
    func dismissPromotion() { promotionVisible = false; markPromotionShown() }

    func completed(_ job: Job, outcome: JobOutcome) {
        guard let recognizer = job.recognizer.flatMap(SpeechRecognizer.init(rawValue:)) else { return }
        let succeeded: Bool
        if case .done = outcome { succeeded = true } else { succeeded = false }
        suggestion.completed(recognizer: recognizer, kind: job.kind, succeeded: succeeded)
        saveSuggestion()
    }

    func diagnostics(base: TranscriptionJob.Diagnostics?) -> TranscriptionJob.Diagnostics {
        .init(started: { base?.started($0) }, finished: { [weak self] job, outcome in
            base?.finished(job, outcome)
            Task { @MainActor [weak self] in self?.completed(job, outcome: outcome) }
        })
    }

    func installerChanged(_ status: PinnedModelInstaller.Status) {
        let wasInstalling = speechInstalling
        if case .installing(let parts, _, _) = status { speechInstalling = parts.contains(.speech) }
        else { speechInstalling = false }
        if wasInstalling != speechInstalling { installationRevision += 1 }
        if speechInstalling {
            if installation != .verified { publish(.installing) }
        } else if case .idle = status { refresh() }
        else if wasInstalling { refresh() }
    }

    /// Resolve installed-model verification before releasing cold-start queue/recording/import admission.
    /// The verifier still runs on its utility worker; awaiting this task does not block the main actor.
    func verifyInstalledSpeech() async {
        refresh()
        if preference == .whistle && whistleCapability.available { return }
        await settleVerification()
    }

    /// Read file facts off-main before changing the displayed state. Only unchecked files need a checking state;
    /// routine refreshes preserve the installed choice, its one-time promotion and an active download's progress.
    func refresh() {
        guard verificationTask == nil, !speechInstalling else { return }
        guard parakeetCapable else { publish(.missing); return }
        let verify = verify, installed = installed, verified = verified
        let revision = installationRevision
        verificationTask = Task { [weak self] in
            let precheck = await Self.fileWork {
                guard installed() else { return .missing }
                return verified() ? .verified : .checking
            }
            guard let self else { return }
            defer {
                self.verificationTask = nil
                // An install that began/ended during this read supersedes it. Once idle, read the new files.
                if revision != self.installationRevision { self.refresh() }
            }
            guard revision == self.installationRevision, !self.speechInstalling else { return }
            guard precheck == .checking else { self.publish(precheck); return }
            self.publish(.checking)
            let result = await Self.fileWork {
                do {
                    _ = try verify()
                    return installed() && verified() ? .verified : .missing
                } catch {
                    return installed() && verified() ? .verified : .unavailable
                }
            }
            guard revision == self.installationRevision, !self.speechInstalling else { return }
            self.publish(result)
        }
    }

    nonisolated private static func fileWork(_ work: @escaping @Sendable () -> ParakeetInstallation) async -> ParakeetInstallation {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(returning: work()) }
        }
    }

    /// Includes a replacement verification when an install superseded an earlier precheck.
    func settleVerification() async {
        while let verificationTask { await verificationTask.value }
    }

    private func publish(_ value: ParakeetInstallation) {
        installation = value
        selection.withLock { $0.installation = value }
        updatePromotion()
        onChange()
    }
    private func updatePromotion() {
        if installation == .verified && preference != .whistle && !defaults.bool(forKey: Key.announced) {
            promotionVisible = true
        } else if installation != .verified || preference == .whistle { promotionVisible = false }
    }
    private func saveSuggestion() { defaults.set(try? JSONEncoder().encode(suggestion), forKey: Key.suggestion) }
}
