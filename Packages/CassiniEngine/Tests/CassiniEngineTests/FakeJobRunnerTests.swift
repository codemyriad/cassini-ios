import Foundation
import Synchronization
import Testing
import CassiniEngine
@testable import CassiniEngineTesting
import CassiniNotebook

@Suite struct FakeJobRunnerTests {
    private enum Bound: Error { case timeout, ended }

    /// The event is the pass condition; this sleep only bounds a broken test's wait.
    private func next<T: Sendable>(_ stream: AsyncStream<T>) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                var iterator = stream.makeAsyncIterator()
                guard let event = await iterator.next() else { throw Bound.ended }
                return event
            }
            group.addTask { try await Task.sleep(for: .seconds(30)); throw Bound.timeout }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    /// `FakeJobRun.outcome()` evaluates `state.outcome`, `state.pauseOnStop`, and `stop.request` under the same
    /// mutex, so disabling `pauseOnStop`, stopping, and finishing cannot interleave between reading `pauseOnStop`
    /// and reading `stop.request`.
    @Test func pauseOnStopAndStopRequestAreEvaluatedAtomically() async throws {
        let stop = StopSignal()
        let (entered, enter) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let gated = Mutex(false)
        let runner = FakeJobRunner(beforeStopRead: {
            let first = gated.withLock { already -> Bool in
                if already { return false }
                already = true
                return true
            }
            guard first else { return }
            enter.yield(())
            release.wait()
        })
        let job = Job(noteID: UUID(), seq: 1, kind: .transcribe, state: .running, language: "en-US",
                      enqueuedAt: Date(timeIntervalSince1970: 0), recognizer: "parakeet")
        let outcomeTask = Task {
            await runner.run(job, stop: stop) { _ in }
        }
        var released = false
        let releaseOnce = {
            guard !released else { return }
            released = true
            release.signal()
        }
        defer { releaseOnce() }

        let run = try await runner.run(0)
        _ = try await next(entered)

        // If `outcome()` released its state mutex before reading `stop.request`, this would succeed and let
        // the worker resume with a stale `pauseOnStop == true` and return `.paused(.user)` instead of `.failed(.memory)`.
        let interleaved = run.trySetPauseOnStop(false)
        #expect(!interleaved, "pauseOnStop must remain locked across the stop.request check")
        if interleaved {
            stop.stop(.pause(.user))
            run.finish(.failed(.memory))
            releaseOnce()
        } else {
            releaseOnce()
            run.pauseOnStop = false
            stop.stop(.pause(.user))
            run.finish(.failed(.memory))
        }

        let outcome = await outcomeTask.value
        #expect(outcome == .failed(.memory))
    }
}
