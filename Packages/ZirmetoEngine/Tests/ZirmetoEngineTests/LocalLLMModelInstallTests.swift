import Foundation
import Synchronization
import Testing
@testable import ZirmetoEngine
import ZirmetoEngineTesting

struct LocalLLMModelInstallTests {
    @Test func titleRefinementCatalogPinMatchesContract() {
        let model = ModelCatalog.titleRefinement
        #expect(model.id == "qwen3.5-0.8b-q4_k_m")
        #expect(model.sourceSha256 == "bd258782e35f7f458f8aced1adc053e6e92e89bc735ba3be89d38a06121dc517")
        #expect(model.artifactBytes == 532_517_120)
        #expect(model.downloadBytes == 519_806_807)
        #expect(model.artifacts.count == 1)
        #expect(model.artifacts[0].name == "qwen3.5-0.8b-q4_k_m.gguf")
        #expect(model.artifacts[0].download?.sha256 == "9f4064917fca2efcf8741db875a9c0ff0920264200dbd8dbd27e3ff63df79a28")
        #expect(model.artifacts[0].download?.url == "https://dist.gocassini.com/models/files/9f4064917fca2efcf8741db875a9c0ff0920264200dbd8dbd27e3ff63df79a28/qwen3.5-0.8b-q4_k_m.gguf.zst")
        // Opt-in only: excluded from bulk consented installs.
        #expect(!ModelCatalog.consented.contains(model))
    }

    @Test func offlineAndLowSpaceAreClassifiedWithoutStartingDownload() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("llm-install-\(UUID().uuidString)", isDirectory: true)
        let called = Mutex(false)

        let offlineInstall = LocalLLMModelInstall(
            root: root,
            storage: FakeStorage(availableBytes: 10_000_000_000),
            online: { false },
            installAction: { _, _ in called.withLock { $0 = true } }
        )
        await offlineInstall.start().value
        #expect(offlineInstall.state == .failed(.offline))
        #expect(!called.withLock { $0 })

        let lowSpaceInstall = LocalLLMModelInstall(
            root: root,
            storage: FakeStorage(availableBytes: 100_000_000),
            online: { true },
            installAction: { _, _ in called.withLock { $0 = true } }
        )
        await lowSpaceInstall.start().value
        #expect(lowSpaceInstall.state == .failed(.noSpace))
        #expect(!called.withLock { $0 })
    }

    @Test func userCancelResetsToIdleNotFailed() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("llm-cancel-\(UUID().uuidString)", isDirectory: true)
        let started = AsyncStream<Void>.makeStream()
        let install = LocalLLMModelInstall(
            root: root,
            storage: FakeStorage(availableBytes: 10_000_000_000),
            online: { true },
            installAction: { _, progress in
                progress(100_000_000, false)
                started.continuation.yield()
                while !Task.isCancelled {
                    try await Task.sleep(for: .milliseconds(5))
                }
                throw CancellationError()
            }
        )

        let task = install.start()
        for await _ in started.stream { break }
        install.cancel()
        await task.value
        #expect(install.state == .idle)
    }

    @Test func progressesThroughDownloadingVerifyingAndIdle() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("llm-ok-\(UUID().uuidString)", isDirectory: true)
        let observed = Mutex<[LocalLLMModelInstall.State]>([])
        let install = LocalLLMModelInstall(
            root: root,
            storage: FakeStorage(availableBytes: 10_000_000_000),
            online: { true },
            onChange: { state in observed.withLock { $0.append(state) } },
            installAction: { model, progress in
                progress((model.downloadBytes + 1) / 2, false)
                progress(model.downloadBytes, true)
            }
        )

        await install.start().value
        #expect(install.state == .idle)
        let states = observed.withLock { $0 }
        #expect(states.contains(.downloading(percent: 50)))
        #expect(states.contains(.verifying))
        #expect(states.last == .idle)
    }

    @Test func unreadyDeviceFailsClosedWithoutStartingDownloadOrProgress() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("llm-unready-\(UUID().uuidString)", isDirectory: true)
        let called = Mutex(false)
        let observed = Mutex<[LocalLLMModelInstall.State]>([])

        let install = LocalLLMModelInstall(
            root: root,
            storage: FakeStorage(availableBytes: 10_000_000_000),
            online: { true },
            ready: { false },
            onChange: { state in observed.withLock { $0.append(state) } },
            installAction: { _, _ in called.withLock { $0 = true } }
        )

        await install.start().value
        #expect(install.state == .failed(.failed))
        #expect(!called.withLock { $0 })
        #expect(observed.withLock { $0 } == [.failed(.failed)])
    }

    @Test func unknownDiskSpaceFailsClosedOnTitleOnlyWithoutStartingDownloadOrProgress() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("llm-unknown-disk-\(UUID().uuidString)", isDirectory: true)
        let called = Mutex(false)
        let observed = Mutex<[LocalLLMModelInstall.State]>([])

        let install = LocalLLMModelInstall(
            root: root,
            storage: FakeStorage(availableBytes: .max),
            online: { true },
            ready: { true },
            onChange: { state in observed.withLock { $0.append(state) } },
            installAction: { _, _ in called.withLock { $0 = true } }
        )

        await install.start().value
        #expect(install.state == .failed(.noSpace))
        #expect(!called.withLock { $0 })
        #expect(observed.withLock { $0 } == [.failed(.noSpace)])
    }

    @Test func retriesSuccessfullyAfterReadinessAndUnknownDiskPressureClear() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("llm-retry-\(UUID().uuidString)", isDirectory: true)
        let readyFlag = Mutex(false)
        let storage = FakeStorage(availableBytes: .max)
        let calls = Mutex(0)
        let observed = Mutex<[LocalLLMModelInstall.State]>([])

        let install = LocalLLMModelInstall(
            root: root,
            storage: storage,
            online: { true },
            ready: { readyFlag.withLock { $0 } },
            onChange: { state in observed.withLock { $0.append(state) } },
            installAction: { model, progress in
                calls.withLock { $0 += 1 }
                progress((model.downloadBytes + 1) / 2, false)
                progress(model.downloadBytes, true)
            }
        )

        await install.start().value
        #expect(install.state == .failed(.failed))
        #expect(calls.withLock { $0 } == 0)
        #expect(observed.withLock { $0 } == [.failed(.failed)])

        readyFlag.withLock { $0 = true }
        await install.start().value
        #expect(install.state == .failed(.noSpace))
        #expect(calls.withLock { $0 } == 0)
        #expect(observed.withLock { $0 } == [.failed(.failed), .failed(.noSpace)])

        storage.set(availableBytes: 10_000_000_000)
        await install.start().value
        #expect(install.state == .idle)
        #expect(calls.withLock { $0 } == 1)
        let states = observed.withLock { $0 }
        #expect(states.contains(.downloading(percent: 0)))
        #expect(states.contains(.downloading(percent: 50)))
        #expect(states.contains(.verifying))
        #expect(states.last == .idle)
    }

    @Test func unknownDiskSpacePreservesUnrelatedModelInstall() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("llm-unrelated-disk-\(UUID().uuidString)", isDirectory: true)
        let otherModel = ModelDescriptor("test-summary-model", "0", [Artifact("model.gguf", 1024, "0")])
        let called = Mutex(false)

        let install = LocalLLMModelInstall(
            model: otherModel,
            root: root,
            storage: FakeStorage(availableBytes: .max),
            online: { true },
            installAction: { _, _ in called.withLock { $0 = true } }
        )

        await install.start().value
        #expect(called.withLock { $0 })
        #expect(install.state == .idle)
    }
}
