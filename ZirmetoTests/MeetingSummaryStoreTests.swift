import Foundation
import Synchronization
import Testing
import ZirmetoEngine
import ZirmetoEngineTesting
import ZirmetoInference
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

    @Test func summaryModelStoreFactoryRequiresPinnedDescriptorForSelectedTier() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("summary-store-factory-\(UUID().uuidString)", isDirectory: true)
        let storage = FakeStorage(availableBytes: 20_000_000_000)
        let directFetcher = DirectPinnedModelFetcher(
            fetcher: ArtifactFetcher(transport: URLSessionTransport(userAgent: "test"), storage: storage)
        )
        let hw = LocalLLMHardwareProfile(platform: .iPhone, totalRamGiB: 8.0, freeRamGiB: 4.5, freeDiskGiB: 20.0, jetsamHeadroomGiB: 4.0)
        let selection = LocalLLMTierSelector.select(hardware: hw)
        #expect(selection.recommendedModelId == "gemma-4-e2b-it-iq4_xs")

        // With no published MODELS.md summary pin, no summary model store is offered.
        let unpinned = AppEnvironment.makeSummaryModelStore(
            root: root,
            summaryModels: [],
            selection: selection,
            fetcher: directFetcher,
            storage: storage,
            online: { true }
        )
        #expect(unpinned == nil)

        // When a pinned descriptor matches the selected tier, a store targeting that exact descriptor is created.
        let sha = String(repeating: "a", count: 64)
        let pinned = ModelDescriptor(
            "gemma-4-e2b-it-iq4_xs",
            sha,
            [Artifact("gemma-4-e2b-it-iq4_xs.gguf", 1024, sha)]
        )
        let store = AppEnvironment.makeSummaryModelStore(
            root: root,
            summaryModels: [pinned],
            selection: selection,
            fetcher: directFetcher,
            storage: storage,
            online: { true }
        )
        #expect(store?.model == pinned)
    }
}
