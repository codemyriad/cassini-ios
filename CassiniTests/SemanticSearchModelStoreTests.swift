import XCTest
import Synchronization
import CassiniEngine
import CassiniEngineTesting
import CassiniNotebook
@testable import Cassini

@MainActor final class SemanticSearchModelStoreTests: XCTestCase {
    func testDownloadVerificationAndTwoStepRemovalLifecycle() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cassini-sem-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let modelDir = ModelCatalog.semanticSearch.directory(in: root)
        let events = Mutex<[String]>([])
        let installedOnDisk: @Sendable () -> Bool = {
            FileManager.default.fileExists(atPath: modelDir.appendingPathComponent(ModelDescriptor.noticeFile).path)
        }
        @MainActor final class Ref { weak var store: SemanticSearchModelStore? }
        let ref = Ref()
        let installer = SemanticSearchInstall(
            root: root,
            storage: FakeStorage(availableBytes: 10 << 30),
            online: { true },
            onChange: { state in
                Task { @MainActor in ref.store?.applyInstallState(state) }
            },
            installAction: { _, progress in
                progress(ModelCatalog.semanticSearch.downloadBytes / 2, false)
                progress(ModelCatalog.semanticSearch.downloadBytes, true)
                try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
                try Data("notice".utf8).write(to: modelDir.appendingPathComponent(ModelDescriptor.noticeFile))
            }
        )
        let store = SemanticSearchModelStore(
            root: root,
            installed: installedOnDisk,
            verified: installedOnDisk,
            verify: installedOnDisk,
            installer: installer
        )
        ref.store = store
        store.onModelReady = { events.withLock { $0.append("ready") } }
        store.onBeforeRemove = { events.withLock { $0.append("beforeRemove") } }
        store.onAfterRemove = { ok in events.withLock { $0.append("afterRemove:\(ok)") } }

        store.refresh()
        XCTAssertFalse(store.isInstalled)
        XCTAssertTrue(store.canDownload)
        XCTAssertFalse(store.canRemove)

        let task = installer.start()
        await task.value
        await Task.yield()
        store.refresh()
        await store.settleVerification()

        XCTAssertTrue(store.isInstalled)
        XCTAssertTrue(store.canRemove)
        XCTAssertFalse(store.canDownload)
        XCTAssertEqual(store.rowStatus, .ready)
        XCTAssertNil(store.errorMessage)

        let removed = await store.remove()
        XCTAssertTrue(removed)
        XCTAssertFalse(store.isInstalled)
        XCTAssertTrue(store.canDownload)
        XCTAssertNil(store.errorMessage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: modelDir.path))
        let recorded = events.withLock { $0 }
        XCTAssertTrue(recorded.contains("beforeRemove"))
        XCTAssertTrue(recorded.contains("afterRemove:true"))
    }

    func testErrorMessageMappingsUseSharedCatalogCopy() {
        XCTAssertEqual(
            SemanticSearchModelStore.errorMessage(for: .offline),
            SemanticSearchCopy.downloadOffline
        )
        XCTAssertEqual(
            SemanticSearchModelStore.errorMessage(for: .timedOut),
            SemanticSearchCopy.downloadTimedOut
        )
        XCTAssertEqual(
            SemanticSearchModelStore.errorMessage(for: .noSpace),
            SemanticSearchCopy.downloadNoSpace
        )
        XCTAssertEqual(
            SemanticSearchModelStore.errorMessage(for: .failed),
            SemanticSearchCopy.downloadFailed
        )
    }

    func testFailedRemovalPublishesRemoveFailedMessage() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cassini-sem-rmfail-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        struct Boom: Error {}
        let store = SemanticSearchModelStore(
            root: root,
            installed: { true },
            verified: { true },
            verify: { true },
            removeAction: { _, _ in throw Boom() }
        )
        store.refresh()
        XCTAssertTrue(store.canRemove)

        let removed = await store.remove()
        XCTAssertFalse(removed)
        XCTAssertTrue(store.removeFailed)
        XCTAssertEqual(store.errorMessage, SemanticSearchCopy.removeFailed)
    }
}
