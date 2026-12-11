import Foundation
import Synchronization
import Testing
@testable import CassiniEngine
import CassiniEngineTesting
import CassiniNotebook

@Suite struct SemanticSearchInstallTests {
    @Test func offlineStartReportsNoConnectionWithoutCallingInstaller() async {
        let dir = TemporaryFolder()
        defer { dir.remove() }
        let called = Mutex(false)
        let installer = SemanticSearchInstall(
            root: dir.root,
            storage: FakeStorage(availableBytes: 10 << 30),
            online: { false },
            installAction: { _, _ in called.withLock { $0 = true } }
        )
        await installer.start().value
        #expect(installer.state == .failed(.offline))
        #expect(!called.withLock { $0 })
    }

    @Test func insufficientFreeSpaceReportsSpaceFailure() async {
        let dir = TemporaryFolder()
        defer { dir.remove() }
        let installer = SemanticSearchInstall(
            root: dir.root,
            storage: FakeStorage(availableBytes: 1024),
            online: { true },
            installAction: { _, _ in Issue.record("Should not start download when storage is full") }
        )
        await installer.start().value
        #expect(installer.state == .failed(.noSpace))
    }

    @Test func downloadPublishesProgressVerifyingThenIdle() async {
        let dir = TemporaryFolder()
        defer { dir.remove() }
        let states = Mutex<[SemanticSearchInstall.State]>([])
        let installer = SemanticSearchInstall(
            root: dir.root,
            storage: FakeStorage(availableBytes: 10 << 30),
            online: { true },
            onChange: { state in states.withLock { $0.append(state) } },
            installAction: { model, progress in
                #expect(model == ModelCatalog.semanticSearch)
                progress((model.downloadBytes + 1) / 2, false)
                progress(model.downloadBytes, true)
            }
        )
        await installer.start().value
        let observed = states.withLock { $0 }
        #expect(observed.contains(.downloading(percent: 0)))
        #expect(observed.contains(.downloading(percent: 50)))
        #expect(observed.contains(.verifying))
        #expect(observed.last == .idle)
        #expect(installer.state == .idle)
    }

    @Test func cancelResetsToIdleNeverFailedAndSerializesNextStart() async {
        let dir = TemporaryFolder()
        defer { dir.remove() }
        let firstStarted = AsyncStream<Void>.makeStream()
        let secondStarted = Mutex(false)
        let activeCount = Mutex(0)
        let overlapDetected = Mutex(false)
        let attempt = Mutex(0)

        let installer = SemanticSearchInstall(
            root: dir.root,
            storage: FakeStorage(availableBytes: 10 << 30),
            online: { true },
            installAction: { _, progress in
                let count = activeCount.withLock { c -> Int in
                    c += 1
                    if c > 1 { overlapDetected.withLock { $0 = true } }
                    return c
                }
                _ = count
                defer { activeCount.withLock { $0 -= 1 } }
                let run = attempt.withLock { n -> Int in n += 1; return n }
                if run == 1 {
                    progress(ModelCatalog.semanticSearch.downloadBytes / 4, false)
                    firstStarted.continuation.yield()
                    try await Task.sleep(for: .seconds(10))
                } else {
                    secondStarted.withLock { $0 = true }
                    progress(ModelCatalog.semanticSearch.downloadBytes, true)
                }
            }
        )

        let first = installer.start()
        var iterator = firstStarted.stream.makeAsyncIterator()
        _ = await iterator.next()
        installer.cancel()
        #expect(installer.state == .idle)

        let second = installer.start()
        await first.value
        await second.value

        #expect(secondStarted.withLock { $0 })
        #expect(!overlapDetected.withLock { $0 })
        #expect(installer.state == .idle)
    }

    @Test func removeModelDeletesInstalledRevisionDirectory() async throws {
        let dir = TemporaryFolder()
        defer { dir.remove() }
        let model = ModelCatalog.semanticSearch
        let modelDir = model.directory(in: dir.root)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        for artifact in model.artifacts {
            let file = modelDir.appendingPathComponent(artifact.name)
            FileManager.default.createFile(atPath: file.path, contents: nil)
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: UInt64(artifact.size))
            try handle.close()
        }
        try Data("notice".utf8).write(to: modelDir.appendingPathComponent(ModelDescriptor.noticeFile))
        let verifier = ModelVerifier()
        verifier.markVerified(model, in: dir.root)
        #expect(verifier.isChecked(model, in: dir.root))

        try await ModelRepository.removeModel(model, in: dir.root, verifier: verifier)
        #expect(!FileManager.default.fileExists(atPath: modelDir.path))
        #expect(!verifier.isChecked(model, in: dir.root))
    }

    @Test func timeoutErrorIsClassifiedSeparatelyFromOfflineAndGenericFailure() async {
        let dir = TemporaryFolder()
        defer { dir.remove() }
        let installer = SemanticSearchInstall(
            root: dir.root,
            storage: FakeStorage(availableBytes: 10 << 30),
            online: { true },
            installAction: { _, _ in throw URLError(.timedOut) }
        )
        await installer.start().value
        #expect(installer.state == .failed(.timedOut))
    }
}
