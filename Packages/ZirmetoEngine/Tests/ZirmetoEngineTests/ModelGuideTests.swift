import Foundation
import Testing
@testable import ZirmetoEngine

@Suite struct ModelGuideTests {
    @Test func fullDeviceWithNoDownloadsOrdersSectionsAndIncludesTradeoff() {
        let facts = ModelGuideFacts(
            whistleAvailable: true,
            whistleSelected: true,
            parakeetCapable: true,
            parakeetState: .notDownloaded(remainingBytes: ModelCatalog.parakeetBytes),
            cohereCapable: true,
            cohereState: .notDownloaded(remainingBytes: ModelCatalog.cohereNanoBytes),
            speakersSupported: true,
            speakersState: .notDownloaded(remainingBytes: ModelCatalog.speakerBytes),
            savedVoicesSupported: true,
            voicesState: .needsTellApart,
            semanticSearchOffered: true,
            semanticSearchState: .notDownloaded(remainingBytes: ModelCatalog.semanticSearchBytes),
            optionalTitleRefinementOffered: false,
            hasPendingRecording: false
        )

        let plan = ModelGuidePlan.build(facts: facts)
        #expect(plan.sections.map(\.id) == [.nano, .ready, .speech, .speakers, .search, .titles])

        let nano = try! #require(plan.sections.first { $0.id == .nano })
        #expect(nano.showsNanoTradeoff == true)
        #expect(nano.entries.map(\.subject) == [.cohereNano])

        let ready = try! #require(plan.sections.first { $0.id == .ready })
        #expect(ready.showsWhistleIncludedLine == true)
        #expect(ready.entries == [ModelGuideModelEntry(subject: .whistle, status: .inUse)])

        let speech = try! #require(plan.sections.first { $0.id == .speech })
        #expect(speech.entries.map(\.subject) == [.whistle, .parakeet, .cohereNano])
        #expect(speech.entries.allSatisfy { $0.includesLanguages })

        let titles = try! #require(plan.sections.first { $0.id == .titles })
        #expect(titles.showsTitleRefinement == false)
    }

    @Test func cohereWithoutParakeetOmitsParakeetComparison() {
        let facts = ModelGuideFacts(
            whistleAvailable: false,
            parakeetCapable: false,
            cohereCapable: true,
            cohereState: .notDownloaded(remainingBytes: ModelCatalog.cohereNanoBytes),
            hasPendingRecording: true
        )

        let plan = ModelGuidePlan.build(facts: facts)
        let nano = try! #require(plan.sections.first { $0.id == .nano })
        #expect(nano.showsNanoTradeoff == false)
        #expect(plan.sections.map(\.id) == [.nano, .speech, .speakers, .search, .titles, .wifi])
    }

    @Test func unsupportedDeviceOmitsUnavailableModelsAndEmptySections() {
        let facts = ModelGuideFacts(
            whistleAvailable: false,
            parakeetCapable: false,
            cohereCapable: false,
            appleSpeechAvailable: false,
            speakersSupported: true,
            speakersState: .notDownloaded(remainingBytes: ModelCatalog.speakerBytes),
            savedVoicesSupported: false,
            voicesState: .offUntilTellApart,
            semanticSearchOffered: false,
            optionalTitleRefinementOffered: false,
            hasPendingRecording: false
        )

        let plan = ModelGuidePlan.build(facts: facts)
        #expect(plan.sections.map(\.id) == [.speakers, .search, .titles])
        let speakers = try! #require(plan.sections.first { $0.id == .speakers })
        #expect(speakers.showsSavedVoicesExplanation == false)
        #expect(speakers.entries.map(\.subject) == [.tellSpeakersApart])

        let search = try! #require(plan.sections.first { $0.id == .search })
        #expect(search.showsSemanticSearchExplanation == false)
        #expect(search.entries.isEmpty)
    }

    @Test func presenceAloneDoesNotMarkSpeechModelUsableOrSelected() {
        let unverified = ModelGuideFacts.speechState(
            installation: .unavailable,
            runnable: true,
            selected: true,
            downloadingPercent: nil,
            remainingBytes: 123
        )
        #expect(unverified == .notDownloaded(remainingBytes: 123))
        #expect(!unverified.isReadyToUse)

        let notRunnable = ModelGuideFacts.speechState(
            installation: .verified,
            runnable: false,
            selected: true,
            downloadingPercent: nil,
            remainingBytes: 0
        )
        #expect(notRunnable == .notDownloaded(remainingBytes: 0))
        #expect(!notRunnable.isReadyToUse)

        let downloading = ModelGuideFacts.speechState(
            installation: .installing,
            runnable: false,
            selected: false,
            downloadingPercent: 42,
            remainingBytes: 100
        )
        #expect(downloading == .downloading(percent: 42))

        let selectedUsable = ModelGuideFacts.speechState(
            installation: .verified,
            runnable: true,
            selected: true,
            downloadingPercent: nil,
            remainingBytes: 0
        )
        #expect(selectedUsable == .inUse)
        #expect(selectedUsable.isReadyToUse)
    }

    @Test func partialAndCompleteInstallsAppearInReadySection() {
        let facts = ModelGuideFacts(
            whistleAvailable: true,
            whistleSelected: false,
            parakeetCapable: true,
            parakeetState: .inUse,
            cohereCapable: true,
            cohereState: .downloaded,
            speakersSupported: true,
            speakersState: .downloaded,
            savedVoicesSupported: true,
            voicesState: .downloaded,
            semanticSearchOffered: true,
            semanticSearchState: .downloaded,
            optionalTitleRefinementOffered: true,
            hasPendingRecording: true
        )

        let plan = ModelGuidePlan.build(facts: facts)
        let ready = try! #require(plan.sections.first { $0.id == .ready })
        #expect(ready.entries.map(\.subject) == [
            .whistle, .parakeet, .cohereNano, .tellSpeakersApart, .recogniseVoices, .semanticSearch
        ])
        #expect(ready.entries[0].status == .included)
        #expect(ready.entries[1].status == .inUse)
        #expect(ready.entries[2].status == .downloaded)
        #expect(plan.sections.first { $0.id == .titles }?.showsTitleRefinement == true)
        #expect(plan.sections.last?.id == .wifi)
    }

    @Test func voiceRecognitionReflectsTellApartPrerequisite() {
        let blockedOn = ModelGuideFacts.voiceRecognitionState(
            speakersStatus: .notDownloaded,
            voicesStatus: .notDownloaded,
            identifySpeakersEnabled: true,
            remainingBytes: ModelCatalog.voiceprintBytes
        )
        #expect(blockedOn == .needsTellApart)

        let blockedOff = ModelGuideFacts.voiceRecognitionState(
            speakersStatus: .notDownloaded,
            voicesStatus: .notDownloaded,
            identifySpeakersEnabled: false,
            remainingBytes: ModelCatalog.voiceprintBytes
        )
        #expect(blockedOff == .offUntilTellApart)

        let ready = ModelGuideFacts.voiceRecognitionState(
            speakersStatus: .ready,
            voicesStatus: .ready,
            identifySpeakersEnabled: true,
            remainingBytes: 0
        )
        #expect(ready == .downloaded)
    }

    @Test func remainingDownloadBytesSubtractsReusablePartialDataOnly() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let model = ModelCatalog.cohereNano
        let fullBytes = model.downloadBytes
        #expect(model.remainingDownloadBytes(in: root) == fullBytes)

        // Write a reusable .part prefix in staging.
        let stage = model.staging(in: root)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        let download = try #require(model.artifacts.first?.download)
        let partFile = stage.appendingPathComponent("\(download.sha256).part")
        let prefixBytes = 4096
        try Data(repeating: 0xAB, count: prefixBytes).write(to: partFile)
        #expect(model.remainingDownloadBytes(in: root) == fullBytes - Int64(prefixBytes))

        // An oversized .part cannot be reused and does not reduce remaining bytes.
        let tinyDownload = Artifact("tiny.bin.zst", 10, "abcdef", "https://dist.gocassini.com/tiny.bin.zst")
        let tinyDecoded = Artifact("tiny.bin", 20, "123456", download: tinyDownload)
        let tinyModel = ModelDescriptor("tiny-test", "123456", [tinyDecoded])
        let tinyStage = tinyModel.staging(in: root)
        try FileManager.default.createDirectory(at: tinyStage, withIntermediateDirectories: true)
        try Data(repeating: 0x01, count: 15).write(to: tinyStage.appendingPathComponent("\(tinyDownload.sha256).part"))
        #expect(tinyModel.remainingDownloadBytes(in: root) == 10)

        // Already-decoded staged file needs 0 bytes.
        try Data(repeating: 0x02, count: 20).write(to: tinyStage.appendingPathComponent("tiny.bin"))
        #expect(tinyModel.remainingDownloadBytes(in: root) == 0)
    }

    @Test func fileDetailsKeepInstalledFootprintSeparateAndIncludeBothChecksums() {
        let facts = ModelGuideFacts(
            whistleAvailable: true,
            parakeetCapable: true,
            cohereCapable: true,
            speakersSupported: true,
            savedVoicesSupported: true,
            semanticSearchOffered: true
        )

        let details = ModelFileDetailsPlan.build(facts: facts)
        #expect(details.entries.map(\.subject) == [
            .whistle, .parakeet, .sileroVad, .cohereNano, .tellSpeakersApart, .recogniseVoices, .semanticSearch
        ])

        let nano = try! #require(details.entries.first { $0.subject == .cohereNano })
        #expect(nano.installedBytes == ModelCatalog.cohereNano.artifactBytes)
        #expect(nano.transferBytes == ModelCatalog.cohereNano.downloadBytes)
        #expect(nano.installedBytes != nano.transferBytes)
        #expect(nano.files.count == 1)
        #expect(nano.files[0].address == ModelCatalog.cohereNanoModel.download?.url)
        #expect(nano.files[0].downloadSha256 == ModelCatalog.cohereNanoModel.download?.sha256)
        #expect(nano.files[0].decodedSha256 == ModelCatalog.cohereNanoModel.sha256)
    }

    @Test func fileDetailsListTheSharedDetectorOnNanoOnlyDevicesAndUseTheBundledWeightSize() throws {
        var facts = ModelGuideFacts(whistleAvailable: true, parakeetCapable: false, cohereCapable: true,
                                    speakersSupported: false, savedVoicesSupported: false, semanticSearchOffered: false)
        let details = ModelFileDetailsPlan.build(facts: facts)
        let whistle = try #require(details.entries.first { $0.subject == .whistle })
        #expect(whistle.installedBytes == 16_919_407)
        #expect(whistle.files.first?.installedBytes == whistle.installedBytes)
        #expect(details.entries.filter { $0.subject == .sileroVad }.count == 1)
        #expect(!details.entries.contains { $0.subject == .parakeet })

        facts.cohereCapable = false
        #expect(ModelFileDetailsPlan.build(facts: facts).entries.map(\.subject) == [.whistle])
    }
}
