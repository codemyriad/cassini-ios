import Foundation
import Synchronization
import CassiniNotebook

/// Explicit, standalone installer for optional Cohere Transcribe 2 Nano Q4_K_M (D-1340).
/// Pressing Download on the Cohere row is the consent for this model alone; it is never part of `ModelPart` or the
/// bulk consent screen. Installs `ModelCatalog.cohereNano` (with double SHA-256 verification and free-space check)
/// and best-effort `ModelCatalog.vad` when missing.
public final class CohereNanoInstall: Sendable {
    public enum State: Hashable, Sendable {
        case idle
        case downloading(percent: Int)
        case verifying
        case failed(JobFailure)
    }

    private struct Fields {
        var state: State = .idle
        var task: Task<Void, Never>?
    }

    private let repository: ModelRepository
    private let storage: any StorageProbe
    private let online: @Sendable () -> Bool
    private let onChange: @Sendable (State) -> Void
    private let fields = Mutex(Fields())

    public init(repository: ModelRepository, storage: any StorageProbe,
                online: @escaping @Sendable () -> Bool,
                onChange: @escaping @Sendable (State) -> Void = { _ in }) {
        self.repository = repository
        self.storage = storage
        self.online = online
        self.onChange = onChange
    }

    public var state: State { fields.withLock { $0.state } }

    /// Required free space before downloading Cohere Transcribe 2 Nano (plus Silero VAD when missing).
    public static func requiredFreeBytes(root: URL) -> Int64 {
        var models: [ModelDescriptor] = []
        if !ModelCatalog.cohereNano.ready(in: root) { models.append(ModelCatalog.cohereNano) }
        if !ModelCatalog.vad.ready(in: root) { models.append(ModelCatalog.vad) }
        guard !models.isEmpty else { return 0 }
        let largest = models.map(\.largestDownloadBytes).max() ?? 0
        return models.reduce(0) { $0 + $1.artifactBytes } + largest + ArtifactFetcher.slackBytes
    }

    /// Starts downloading Cohere Transcribe 2 Nano if not already installing. Returns the running task.
    @discardableResult
    public func start() -> Task<Void, Never> {
        let existing: Task<Void, Never>? = fields.withLock { $0.task }
        if let existing { return existing }
        let task = Task { [self] in
            await self.run()
        }
        fields.withLock { $0.task = task }
        return task
    }

    /// Cancels an active download; user cancel resets to `.idle` rather than `.failed`.
    public func cancel() {
        let task: Task<Void, Never>? = fields.withLock {
            let t = $0.task
            $0.task = nil
            $0.state = .idle
            return t
        }
        task?.cancel()
        onChange(.idle)
    }

    private func run() async {
        defer { fields.withLock { $0.task = nil } }
        let root = repository.root
        if ModelCatalog.cohereNano.ready(in: root) {
            if !ModelCatalog.vad.ready(in: root), online() {
                try? await repository.installModel(ModelCatalog.vad) { _, _ in }
            }
            publish(.idle)
            return
        }
        guard online() else {
            publish(.failed(.download(.noConnection)))
            return
        }
        let needed = Self.requiredFreeBytes(root: root)
        let available = storage.availableBytes(at: root)
        if available < needed {
            publish(.failed(.space))
            return
        }
        publish(.downloading(percent: 0))
        let total = max(1, ModelCatalog.cohereNano.downloadBytes)
        do {
            try await repository.installModel(ModelCatalog.cohereNano) { [self] done, verifying in
                if verifying {
                    self.publish(.verifying)
                } else {
                    let pct = Int(min(100, max(0, (done * 100) / total)))
                    self.publish(.downloading(percent: pct))
                }
            }
            if !ModelCatalog.vad.ready(in: root), online(), !Task.isCancelled {
                try? await repository.installModel(ModelCatalog.vad) { _, _ in }
            }
            publish(.idle)
        } catch is CancellationError {
            publish(.idle)
        } catch let error as ModelError {
            if ModelInstaller.isCancellation(error) {
                publish(.idle)
            } else {
                publish(.failed(error.failure))
            }
        } catch {
            if ModelInstaller.isCancellation(error) {
                publish(.idle)
            } else {
                publish(.failed(.modelDownload))
            }
        }
    }

    private func publish(_ state: State) {
        let changed = fields.withLock { fields -> Bool in
            if fields.state == state { return false }
            fields.state = state
            return true
        }
        if changed { onChange(state) }
    }
}
