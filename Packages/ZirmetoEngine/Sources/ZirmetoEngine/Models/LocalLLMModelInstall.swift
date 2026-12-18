import Foundation
import Synchronization
import ZirmetoNotebook

/// Fetches a pinned model's seekable Zstandard artifacts directly from their immutable `dist.gocassini.com` URLs
/// without requiring `manifest.json` or a Cloudflare Worker deployment ID (D-1494 / D-1530 pin rule).
/// Verifies both compressed bytes/SHA-256 and decoded bytes/`source_sha256` via `ArtifactFetcher.fetchCompressed`.
public struct DirectPinnedModelFetcher: ModelFetching {
    public let fetcher: ArtifactFetcher
    public let redirects: RedirectPolicy
    public let decoder: (any Decompressing)?
    public let noticeURL: String

    public init(
        fetcher: ArtifactFetcher,
        redirects: RedirectPolicy = .downloads,
        decoder: (any Decompressing)? = nil,
        noticeURL: String = ModelCatalog.noticeURL
    ) {
        self.fetcher = fetcher
        self.redirects = redirects
        self.decoder = decoder
        self.noticeURL = noticeURL
    }

    public func fetch(_ model: ModelDescriptor, into directory: URL,
                      progress: @escaping @Sendable (Int64, Bool) -> Void) async throws {
        guard let decoder else { throw ModelError(.modelInstall, "No Zstandard decoder") }
        try Task.checkCancellation()
        // Fetch host NOTICE.txt when available; fall back to a minimal notice if unavailable so
        // direct immutable artifact downloads never block on non-artifact metadata.
        do {
            try await fetcher.fetchNotice(noticeURL, into: directory, redirects: redirects)
        } catch {
            if ModelInstaller.isCancellation(error) { throw error }
            let fallbackNotice = directory.appendingPathComponent(ModelDescriptor.noticeFile)
            if !FileManager.default.fileExists(atPath: fallbackNotice.path) {
                let text = "Pinned model \(model.pin) downloaded from https://\(ModelCatalog.distHost)\n"
                try Data(text.utf8).write(to: fallbackNotice, options: .atomic)
            }
        }
        var completed: Int64 = 0
        for (index, artifact) in model.artifacts.enumerated() {
            guard let download = artifact.download, !download.url.isEmpty else {
                throw ModelError(.modelInstall, "\(artifact.name) has no pinned download")
            }
            let done = completed
            let last = index == model.artifacts.count - 1
            try await fetcher.fetchCompressed(
                download.url,
                download: download,
                artifact: artifact,
                into: directory,
                decoder: decoder,
                redirects: redirects
            ) { bytes, verifying in
                if verifying && !last {
                    progress(done + download.size, false)
                } else {
                    progress(done + bytes, verifying)
                }
            }
            completed += download.size
        }
    }
}

/// Explicit, standalone installer for optional local LLM GGUF models (default: `ModelCatalog.titleRefinement`,
/// `qwen3.5-0.8b-q4_k_m`, D-1530 / D-1494). Pressing Download in Settings is explicit consent for this model alone;
/// it is never part of `ModelPart` or bulk auto-install. Verifies compressed and decoded SHA-256 and checks free
/// storage before staging.
public final class LocalLLMModelInstall: Sendable {
    public enum Failure: Hashable, Sendable {
        case offline
        case timedOut
        case noSpace
        case failed
    }

    public enum State: Hashable, Sendable {
        case idle
        case downloading(percent: Int)
        case verifying
        case failed(Failure)
    }

    public typealias ModelInstallAction = @Sendable (ModelDescriptor, @escaping @Sendable (Int64, Bool) -> Void) async throws -> Void

    private struct Fields {
        var state: State = .idle
        var generation: UInt64 = 0
        var activeTask: Task<Void, Never>?
        var drainingTask: Task<Void, Never>?
        var drainingGeneration: UInt64 = 0
    }

    public let model: ModelDescriptor
    private let root: URL
    private let storage: any StorageProbe
    private let online: @Sendable () -> Bool
    private let ready: @Sendable () -> Bool
    private let onChange: @Sendable (State) -> Void
    private let installAction: ModelInstallAction
    private let fields = Mutex(Fields())

    public convenience init(
        model: ModelDescriptor = ModelCatalog.titleRefinement,
        root: URL,
        fetcher: DirectPinnedModelFetcher,
        verifier: ModelVerifier = .shared,
        storage: any StorageProbe,
        online: @escaping @Sendable () -> Bool,
        ready: @escaping @Sendable () -> Bool = { true },
        onChange: @escaping @Sendable (State) -> Void = { _ in }
    ) {
        let repository = ModelRepository(
            root: root,
            consent: NoConsentRecords(),
            fetcher: fetcher,
            verifier: verifier
        )
        self.init(
            model: model,
            root: root,
            storage: storage,
            online: online,
            ready: ready,
            onChange: onChange,
            installAction: { descriptor, progress in
                try await repository.installModel(descriptor, progress: progress)
            }
        )
    }

    public init(
        model: ModelDescriptor = ModelCatalog.titleRefinement,
        root: URL,
        storage: any StorageProbe,
        online: @escaping @Sendable () -> Bool,
        ready: @escaping @Sendable () -> Bool = { true },
        onChange: @escaping @Sendable (State) -> Void = { _ in },
        installAction: @escaping ModelInstallAction
    ) {
        self.model = model
        self.root = root
        self.storage = storage
        self.online = online
        self.ready = ready
        self.onChange = onChange
        self.installAction = installAction
    }

    public var state: State { fields.withLock { $0.state } }

    /// Required free space before downloading `model` (staging compressed + decoded + slack).
    public static func requiredFreeBytes(for model: ModelDescriptor = ModelCatalog.titleRefinement, root: URL) -> Int64 {
        guard !model.ready(in: root) else { return 0 }
        return model.artifactBytes + model.largestDownloadBytes + ArtifactFetcher.slackBytes
    }

    /// Starts downloading `model` if not already installing. Serializes behind any unwinding cancelled task so two
    /// installers never race on the staging directory.
    @discardableResult
    public func start() -> Task<Void, Never> {
        fields.withLock { fields in
            if let existing = fields.activeTask { return existing }
            fields.generation &+= 1
            let gen = fields.generation
            let previous = fields.drainingTask
            let task = Task { [self] in
                if let previous {
                    await previous.value
                }
                await self.run(generation: gen)
            }
            fields.activeTask = task
            return task
        }
    }

    /// Cancels an active download; user cancel resets to `.idle` rather than `.failed` (BUG-CLASSES #15).
    public func cancel() {
        let (task, changed): (Task<Void, Never>?, Bool) = fields.withLock { fields in
            let currentTask = fields.activeTask
            let currentGen = fields.generation
            fields.generation &+= 1
            fields.activeTask = nil
            if let currentTask {
                fields.drainingTask = currentTask
                fields.drainingGeneration = currentGen
            }
            let didChange = fields.state != .idle
            fields.state = .idle
            return (currentTask, didChange)
        }
        task?.cancel()
        if changed { onChange(.idle) }
    }

    private func run(generation: UInt64) async {
        defer {
            fields.withLock { fields in
                if fields.generation == generation {
                    fields.activeTask = nil
                }
                if fields.drainingGeneration == generation {
                    fields.drainingTask = nil
                }
            }
        }
        guard isCurrent(generation), !Task.isCancelled else { return }
        if model.ready(in: root) {
            publish(.idle, generation: generation)
            return
        }
        guard ready() else {
            publish(.failed(.failed), generation: generation)
            return
        }
        guard online() else {
            publish(.failed(.offline), generation: generation)
            return
        }
        let needed = Self.requiredFreeBytes(for: model, root: root)
        let available = storage.availableBytes(at: root)
        if available < needed || (model.id == ModelCatalog.titleRefinementDistID && available == .max) {
            publish(.failed(.noSpace), generation: generation)
            return
        }
        publish(.downloading(percent: 0), generation: generation)
        let total = max(1, model.downloadBytes)
        do {
            try await installAction(model) { [self] done, verifying in
                if verifying {
                    self.publish(.verifying, generation: generation)
                } else {
                    let pct = Int(min(100, max(0, (done * 100) / total)))
                    self.publish(.downloading(percent: pct), generation: generation)
                }
            }
            guard isCurrent(generation), !Task.isCancelled else { return }
            publish(.idle, generation: generation)
        } catch {
            guard isCurrent(generation), !Task.isCancelled, !ModelInstaller.isCancellation(error) else {
                publish(.idle, generation: generation)
                return
            }
            publish(.failed(Self.classify(error)), generation: generation)
        }
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        fields.withLock { $0.generation == generation }
    }

    private func publish(_ next: State, generation: UInt64) {
        let shouldNotify: Bool = fields.withLock { fields in
            guard fields.generation == generation, fields.state != next else { return false }
            fields.state = next
            return true
        }
        if shouldNotify { onChange(next) }
    }

    public static func classify(_ error: any Error) -> Failure {
        if let modelError = error as? ModelError {
            if let code = modelError.urlErrorCode {
                switch code {
                case .timedOut: return .timedOut
                case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost,
                     .cannotConnectToHost, .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed:
                    return .offline
                default:
                    break
                }
            }
            switch modelError.failure {
            case .download(.noConnection): return .offline
            case .download(.notEnoughStorage), .space: return .noSpace
            default: return .failed
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                return .offline
            case .timedOut:
                return .timedOut
            default:
                return .failed
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteOutOfSpaceError {
            return .noSpace
        }
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == ENOSPC {
            return .noSpace
        }
        return .failed
    }
}

private struct NoConsentRecords: ModelConsentRecords {
    func consentAt() async -> Date? { nil }
    func recordConsent() async {}
    func recordDeclined() async {}
}
