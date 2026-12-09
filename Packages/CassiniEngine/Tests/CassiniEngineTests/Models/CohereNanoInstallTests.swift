import CassiniEngine
import CassiniNotebook
import Foundation
import Synchronization
import Testing

@Suite struct CohereNanoInstallTests {
    private struct PlentyOfSpace: StorageProbe {
        func availableBytes(at url: URL) -> Int64 { 20 << 30 }
    }

    private final class Gate: @unchecked Sendable {
        private let lock = Mutex<(opened: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

        func open() {
            let waiters = lock.withLock { state -> [CheckedContinuation<Void, Never>] in
                state.opened = true
                let w = state.waiters
                state.waiters = []
                return w
            }
            for w in waiters { w.resume() }
        }

        func wait() async {
            await withCheckedContinuation { cont in
                let shouldResume = lock.withLock { state -> Bool in
                    if state.opened { return true }
                    state.waiters.append(cont)
                    return false
                }
                if shouldResume { cont.resume() }
            }
        }
    }

    @Test func cancelFollowedByStartSerializesAndNeverClobbersNewRun() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cohere-install-race-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let run1Entered = Gate()
        let allowRun1Exit = Gate()
        let run2Entered = Gate()
        let allowRun2Finish = Gate()

        let activeConcurrency = Mutex(0)
        let maxConcurrency = Mutex(0)
        let runCounter = Mutex(0)
        let observedStates = Mutex<[CohereNanoInstall.State]>([])

        let installer = CohereNanoInstall(
            root: dir,
            storage: PlentyOfSpace(),
            online: { true },
            onChange: { state in
                observedStates.withLock { $0.append(state) }
            },
            installAction: { model, progress in
                guard model == ModelCatalog.cohereNano else { return }
                let runID = runCounter.withLock { $0 += 1; return $0 }
                let current = activeConcurrency.withLock { $0 += 1; return $0 }
                maxConcurrency.withLock { $0 = max($0, current) }
                defer { activeConcurrency.withLock { $0 -= 1 } }

                if runID == 1 {
                    progress(10, false)
                    run1Entered.open()
                    // Ignore cancellation briefly to simulate unwinding I/O on the staging directory.
                    await allowRun1Exit.wait()
                    throw CancellationError()
                } else {
                    progress(ModelCatalog.cohereNano.downloadBytes / 2, false)
                    run2Entered.open()
                    await allowRun2Finish.wait()
                    if Task.isCancelled { throw CancellationError() }
                }
            }
        )

        // 1. Start run 1 and wait until it is inside installAction.
        let task1 = installer.start()
        await run1Entered.wait()

        // 2. Cancel run 1 while it is still unwinding, then immediately start run 2.
        installer.cancel()
        #expect(installer.state == .idle)
        let task2 = installer.start()

        // Run 2 must NOT overlap run 1 while run 1 is still unwinding!
        #expect(runCounter.withLock { $0 } == 1)

        // 3. Let run 1 finish unwinding. Its stale defer/cleanup must NOT cancel or hide run 2.
        allowRun1Exit.open()
        await task1.value

        // 4. Run 2 now enters installAction and reports downloading(50).
        await run2Entered.wait()
        #expect(maxConcurrency.withLock { $0 } == 1)
        #expect(installer.state == .downloading(percent: 50))

        // 5. Complete run 2 cleanly.
        allowRun2Finish.open()
        await task2.value
        #expect(installer.state == .idle)
        #expect(runCounter.withLock { $0 } == 2)
    }
}
