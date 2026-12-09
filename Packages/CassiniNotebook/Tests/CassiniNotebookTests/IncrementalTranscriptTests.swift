import CassiniCore
import Testing
@testable import CassiniNotebook

/// Android's IncrementalTranscriptTest, one to one. The restore case round-trips the typed state; the checkpoint.json
/// codec of `recognition.chunks` comes with CheckpointState version 2.
@Suite struct IncrementalTranscriptTests {
    let rate = Limits.asrRate

    final class Calls<T> { var values: [T] = [] }

    /// A word per second, encoded in the audio itself so placement and borrowed-buffer handling are checked
    /// independently of the window's reported offset.
    func perSecond(_ speaker: String, _ calls: Calls<Int64>) -> (PcmAudio, Int64) throws -> Transcript {
        let rate = self.rate
        return { audio, start in
            calls.values.append(start)
            return Transcript((0..<(audio.samples.count / rate)).map { second in
                Word(speaker, Int64(second) * 1000, Int64(second) * 1000 + 600, "word\(Int(audio.samples[second * rate]))")
            })
        }
    }

    // ports: IncrementalTranscriptTest#publishesBeforeEndAndReconcilesOverlapsOnRecordingClock
    @Test func publishesBeforeEndAndReconcilesOverlapsOnRecordingClock() throws {
        let calls = Calls<Int64>()
        let pipeline = try IncrementalTranscript(recognize: perSecond("spk_1", calls))
        var borrowed = [Float](repeating: 0, count: rate)
        var reports: [(Int64, [Word])] = []
        for second in 0..<70 {
            for i in borrowed.indices { borrowed[i] = Float(second) }
            try pipeline.accept(borrowed, count: borrowed.count) { done, words in reports.append((done, words)) }
            if second == 26 { #expect(reports.isEmpty) }
            if second == 27 {
                #expect(reports.count == 1)
                #expect(reports.first?.0 == 28_000)
                #expect(reports.first?.1.count == 28)
            }
        }
        for i in borrowed.indices { borrowed[i] = -1 }
        let result = try pipeline.finish()
        #expect(calls.values == [0, 26_000, 52_000])
        #expect(result.words.map(\.text) == (0..<70).map { "word\($0)" })
        #expect(result.words.map(\.startMs) == (0..<70).map { Int64($0) * 1000 })
        // Later merges must not mutate lists already delivered to the UI.
        #expect(reports.first?.1.count == 28)
    }

    // ports: IncrementalTranscriptTest#exactWindowDoesNotRecognizeTheRetainedOverlapAgain
    @Test func exactWindowDoesNotRecognizeTheRetainedOverlapAgain() throws {
        let calls = Calls<Int>()
        let pipeline = try IncrementalTranscript { _, _ in calls.values.append(1); return Transcript([]) }
        try pipeline.accept([Float](repeating: 0, count: 28 * rate), count: 28 * rate)
        _ = try pipeline.finish()
        #expect(calls.values.count == 1)
    }

    // ports: IncrementalTranscriptTest#shortAndEmptyInputsFlushOnlyRealAudio
    @Test func shortAndEmptyInputsFlushOnlyRealAudio() throws {
        for count in [0, 17, rate * 3 + 11] {
            let sizes = Calls<Int>()
            let pipeline = try IncrementalTranscript { audio, _ in sizes.values.append(audio.samples.count); return Transcript([]) }
            try pipeline.accept([Float](repeating: 0, count: count), count: count)
            _ = try pipeline.finish()
            #expect(sizes.values == (count == 0 ? [] : [count]))
        }
    }

    /// Android interrupts the thread; iOS cancels the task.
    // ports: IncrementalTranscriptTest#cancellationStopsBeforeRecognition
    @Test func cancellationStopsBeforeRecognition() async {
        let rate = self.rate
        let (error, calls) = await Task { () -> ((any Error)?, Int) in
            let calls = Calls<Int>()
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                let pipeline = try IncrementalTranscript { _, _ in calls.values.append(1); return Transcript([]) }
                try pipeline.accept([Float](repeating: 0, count: 28 * rate), count: 28 * rate)
                return (nil, calls.values.count)
            } catch {
                return (error, calls.values.count)
            }
        }.value
        #expect(error is CancellationError, "Cancelled audio must not start inference")
        #expect(calls == 0)
    }

    // ports: IncrementalTranscriptTest#restoredBorrowedBufferTailContinuesWithoutRepeatingCompletedWindows
    @Test func restoredBorrowedBufferTailContinuesWithoutRepeatingCompletedWindows() throws {
        let calls = Calls<Int64>()
        let recognize = perSecond("voice", calls)
        let audio = (0..<(70 * rate)).map { Float($0 / rate) }
        let original = try IncrementalTranscript(recognize: recognize)
        let split = 28 * rate + 177
        try original.accept(Array(audio[0..<split]), count: split)
        let saved = original.checkpoint()
        #expect(original.doneMs == 28000)
        let restored = try IncrementalTranscript(restored: saved, recognize: recognize)
        #expect(restored.positionSamples == Int64(split))
        try restored.accept(Array(audio[split...]), count: audio.count - split)
        let result = try restored.finish()
        #expect(calls.values == [0, 26000, 52000])
        #expect(result.words.map(\.text) == (0..<70).map { "word\($0)" })
    }

    @Test func seamReconciliationPreservesRepetitionsInteriorWordsShiftedPhrasesAndClampedBoundaries() throws {
        func runTwoWindows(_ first: [Word], _ second: [Word]) throws -> [Word] {
            var index = 0
            let pipeline = try IncrementalTranscript { _, offsetMs in
                let current = index == 0 ? first : second
                index += 1
                return Transcript(current.map { $0.with(startMs: $0.startMs - offsetMs, endMs: $0.endMs - offsetMs) })
            }
            let silence = [Float](repeating: 0, count: rate)
            for _ in 0..<29 {
                try pipeline.accept(silence, count: silence.count)
            }
            let transcript = try pipeline.finish()
            #expect(index == 2)
            return transcript.words
        }

        // Distinct rapid repetitions without temporal overlap survive across the 26–28 s seam.
        let repeated = try runTwoWindows(
            [Word("source", 26_000, 26_100, "yes")],
            [Word("source", 26_200, 26_300, "yes")]
        )
        #expect(repeated == [Word("source", 26_000, 26_100, "yes"), Word("source", 26_200, 26_300, "yes")])

        // Recovered interior word merges in chronological order between matched anchors.
        let interior = try runTwoWindows(
            [Word("source", 26_000, 26_200, "one"), Word("source", 26_600, 26_800, "three")],
            [Word("source", 26_010, 26_210, "one"), Word("source", 26_300, 26_500, "two"), Word("source", 26_590, 26_790, "three")]
        )
        #expect(interior == [
            Word("source", 26_000, 26_200, "one"),
            Word("source", 26_300, 26_500, "two"),
            Word("source", 26_600, 26_800, "three"),
        ])

        // Shifted adjacent phrase deduplicates once via shift-consistency support.
        let shifted = try runTwoWindows(
            [Word("source", 26_400, 26_500, "I"), Word("source", 26_500, 26_660, "can"),
             Word("source", 26_660, 26_820, "pass"), Word("source", 26_820, 26_980, "it")],
            [Word("source", 26_960, 27_120, "pass"), Word("source", 27_120, 27_280, "it"),
             Word("source", 27_280, 27_440, "to")]
        )
        #expect(shifted.map(\.text) == ["I", "can", "pass", "it", "to"])

        // Zero-length copy clamped at the 28 s overlap end yields to the later window's copy with duration.
        let clamped = try runTwoWindows(
            [Word("source", 25_300, 25_500, "before"), Word("source", 28_000, 28_000, "final")],
            [Word("source", 27_800, 27_950, "final"), Word("source", 28_100, 28_300, "after")]
        )
        #expect(clamped == [
            Word("source", 25_300, 25_500, "before"),
            Word("source", 27_800, 27_950, "final"),
            Word("source", 28_100, 28_300, "after"),
        ])

        // Phone-shifted overlapping copy >200 ms apart ("stopwatch") still deduplicates once.
        let stopwatch = try runTwoWindows(
            [Word("source", 26_368, 26_448, "of"), Word("source", 26_448, 26_928, "stopwatch.")],
            [Word("source", 26_668, 27_228, "Stopwatch"), Word("source", 27_228, 27_388, "that")]
        )
        #expect(stopwatch.map { SeamMerge.normalize($0.text) } == ["of", "stopwatch", "that"])

        // Split reading ("ahead" vs "a head") takes one whole reading, never both.
        let split = try runTwoWindows(
            [Word("source", 26_300, 26_500, "that"), Word("source", 26_800, 27_240, "ahead")],
            [Word("source", 26_310, 26_500, "that"), Word("source", 26_840, 26_920, "a"),
             Word("source", 26_920, 27_280, "head"), Word("source", 27_500, 27_800, "after")]
        )
        #expect(split.map(\.text) == ["that", "a", "head", "after"])

        let splitAlone = try runTwoWindows(
            [Word("source", 26_800, 27_240, "ahead")],
            [Word("source", 26_840, 26_920, "a"), Word("source", 26_920, 27_280, "head")]
        ).map(\.text)
        #expect([["ahead"], ["a", "head"]].contains(splitAlone), "\(splitAlone)")

        // Disjoint non-aligned words do not take the repetition shortcut (they fall through to the clean-instant cut).
        let splitDisjoint = try runTwoWindows(
            [Word("source", 26_400, 26_800, "ahead")],
            [Word("source", 26_840, 26_920, "a"), Word("source", 26_920, 27_280, "head")]
        ).map(\.text)
        #expect(splitDisjoint != ["ahead", "a", "head"], "\(splitDisjoint)")

        // Single word shifted 220 ms with a tiny 20 ms gap on one side of the cut must not double into "okay okay".
        let shiftedSingle = try runTwoWindows(
            [Word("source", 26_500, 26_700, "okay")],
            [Word("source", 26_720, 26_920, "okay")]
        )
        #expect(shiftedSingle.map(\.text) == ["okay"])

        // Consistent timestamp shift (-300 ms) combined with a recovered interior word keeps exact spoken order AND monotonic (startMs, endMs).
        let shiftedInterior = try runTwoWindows(
            [Word("source", 26_400, 26_480, "a"), Word("source", 26_500, 26_580, "b"),
             Word("source", 26_800, 26_880, "d"), Word("source", 26_900, 26_980, "e")],
            [Word("source", 26_100, 26_180, "a"), Word("source", 26_200, 26_280, "b"),
             Word("source", 26_300, 26_380, "c"), Word("source", 26_500, 26_580, "d"),
             Word("source", 26_600, 26_680, "e")]
        )
        #expect(shiftedInterior.map(\.text) == ["a", "b", "c", "d", "e"])
        #expect(zip(shiftedInterior, shiftedInterior.dropFirst()).allSatisfy {
            ($0.startMs, $0.endMs) <= ($1.startMs, $1.endMs)
        })
    }
}
