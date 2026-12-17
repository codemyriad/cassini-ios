import Foundation
import Synchronization
import Testing
import ZirmetoEngine
import ZirmetoNotebook
@testable import Zirmeto

@MainActor
struct MeetingSummaryStoreTests {
    @Test func summaryStoreTracksGeneratingErrorAndCancelStates() {
        let store = MeetingSummaryStore(service: nil)
        let id = UUID()
        #expect(store.state(for: id) == .idle)

        store.updateState(.generating, for: id)
        #expect(store.state(for: id) == .generating)

        store.updateState(.generatingTitle, for: id)
        #expect(store.state(for: id) == .generatingTitle)

        store.cancel(noteID: id)
        #expect(store.state(for: id) == .idle)

        store.summarize(noteID: id)
        #expect(store.state(for: id) == .failed(.runtimeUnavailable))
    }

    @Test func localLLMModelStoreTracksInstallVerificationAndRemoval() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("local-llm-store-\(UUID().uuidString)", isDirectory: true)
        let onDisk = Mutex(false)
        let store = LocalLLMModelStore(
            root: root,
            installed: { onDisk.withLock { $0 } },
            verified: { onDisk.withLock { $0 } },
            verify: { onDisk.withLock { $0 } },
            installer: nil,
            removeAction: { _, _ in onDisk.withLock { $0 = false } }
        )

        store.refresh()
        #expect(store.installation == .missing)
        #expect(store.rowStatus == .notDownloaded)
        #expect(!store.canRemove)

        onDisk.withLock { $0 = true }
        store.refresh()
        #expect(store.installation == .verified)
        #expect(store.isInstalled)
        #expect(store.rowStatus == .ready)
        #expect(store.canRemove)

        let removed = await store.remove()
        #expect(removed)
        #expect(!store.isInstalled)
        #expect(store.installation == .missing)
    }
}
