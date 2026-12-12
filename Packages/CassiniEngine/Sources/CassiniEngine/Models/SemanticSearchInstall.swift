import Foundation
import Synchronization
import CassiniNotebook

/// Explicit, standalone installer for optional EmbeddingGemma 2 text INT8 (`embeddinggemma-2-text-int8`, D119.1 / D-1398).
/// Pressing Download on the Semantic search row is the consent for this model alone; it is never part of `ModelPart` or
/// the bulk consent screen. Installs `ModelCatalog.semanticSearch` with double SHA-256 verification and free-space check.
public final class SemanticSearchInstall: Sendable {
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

    private let root: URL
    private let storage: any StorageProbe
    private let online: @Sendable () -> Bool
    private let onChange: @Sendable (State) -> Void
    private let installAction: ModelInstallAction
    private let fields = Mutex(Fields())

    public convenience init(repository: ModelRepository, storage: any StorageProbe,
                            online: @escaping @Sendable () -> Bool,
                            onChange: @escaping @Sendable (State) -> Void = { _ in }) {
        self.init(
            root: repository.root,
            storage: storage,
            online: online,
            onChange: onChange,
            installAction: { model, progress in
                try await repository.installModel(model, progress: progress)
            }
        )
    }

    public init(root: URL, storage: any StorageProbe,
                online: @escaping @Sendable () -> Bool,
                onChange: @escaping @Sendable (State) -> Void = { _ in },
                installAction: @escaping ModelInstallAction) {
        self.root = root
        self.storage = storage
        self.online = online
        self.onChange = onChange
        self.installAction = installAction
    }

    public var state: State { fields.withLock { $0.state } }

    /// Required free space before downloading `ModelCatalog.semanticSearch`.
    public static func requiredFreeBytes(root: URL) -> Int64 {
        let model = ModelCatalog.semanticSearch
        guard !model.ready(in: root) else { return 0 }
        return model.artifactBytes + model.largestDownloadBytes + ArtifactFetcher.slackBytes
    }

    /// Starts downloading `ModelCatalog.semanticSearch` if not already installing. If a prior cancelled run is still
    /// unwinding, the new run serializes behind it so two installers never race on the staging directory.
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

    /// Cancels an active download; user cancel resets to `.idle` rather than `.failed` (BUG-CLASSES #15). Retains
    /// ownership of the unwinding task in `drainingTask` until it exits and advances `generation` so stale cleanup
    /// cannot clobber a subsequent `start()`.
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
        if ModelCatalog.semanticSearch.ready(in: root) {
            publish(.idle, generation: generation)
            return
        }
        guard online() else {
            publish(.failed(.offline), generation: generation)
            return
        }
        let needed = Self.requiredFreeBytes(root: root)
        let available = storage.availableBytes(at: root)
        if available < needed {
            publish(.failed(.noSpace), generation: generation)
            return
        }
        publish(.downloading(percent: 0), generation: generation)
        let total = max(1, ModelCatalog.semanticSearch.downloadBytes)
        do {
            try await installAction(ModelCatalog.semanticSearch) { [self] done, verifying in
                if verifying {
                    self.publish(.verifying, generation: generation)
                } else {
                    let pct = Int(min(100, max(0, (done * 100) / total)))
                    self.publish(.downloading(percent: pct), generation: generation)
                }
            }
            publish(.idle, generation: generation)
        } catch is CancellationError {
            publish(.idle, generation: generation)
        } catch let error as URLError {
            if error.code == .cancelled {
                publish(.idle, generation: generation)
            } else {
                publish(.failed(Self.classify(urlError: error, online: online)), generation: generation)
            }
        } catch let error as ModelError {
            if ModelInstaller.isCancellation(error) {
                publish(.idle, generation: generation)
            } else {
                publish(.failed(Self.classify(modelError: error, online: online)), generation: generation)
            }
        } catch {
            if ModelInstaller.isCancellation(error) {
                publish(.idle, generation: generation)
            } else {
                publish(.failed(.failed), generation: generation)
            }
        }
    }

    public static func classify(urlError: URLError, online: () -> Bool = { true }) -> Failure {
        classify(urlErrorCode: urlError.code, online: online)
    }

    public static func classify(urlErrorCode code: URLError.Code, online: () -> Bool = { true }) -> Failure {
        switch code {
        case .timedOut:
            return .timedOut
        case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost,
             .cannotConnectToHost, .dnsLookupFailed, .internationalRoamingOff,
             .dataNotAllowed:
            return .offline
        default:
            return online() ? .failed : .offline
        }
    }

    public static func classify(modelError: ModelError, online: () -> Bool = { true }) -> Failure {
        if let code = modelError.urlErrorCode {
            return classify(urlErrorCode: code, online: online)
        }
        switch modelError.failure {
        case .download(.noConnection):
            return .offline
        case .space, .download(.notEnoughStorage):
            return .noSpace
        case .modelDownload:
            return online() ? .failed : .offline
        default:
            return .failed
        }
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        fields.withLock { $0.generation == generation }
    }

    private func publish(_ state: State, generation: UInt64) {
        let changed = fields.withLock { fields -> Bool in
            guard fields.generation == generation else { return false }
            if fields.state == state { return false }
            fields.state = state
            return true
        }
        if changed { onChange(state) }
    }
}
