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

    @Test func seamSplicePreservesPhoneShiftedWordsSplitReadingsAndClampedBoundaries() throws {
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

        // Closer non-overlapping anchor ("stop", 150 ms shift) must still beat an earlier anchor ("do") so "not" is never dropped.
        let doNotStop = try runTwoWindows(
            [Word("source", 26_200, 26_300, "do"), Word("source", 26_500, 26_600, "not"), Word("source", 26_900, 27_000, "stop")],
            [Word("source", 26_210, 26_310, "do"), Word("source", 27_050, 27_150, "stop")]
        )
        #expect(doNotStop.map(\.text) == ["do", "not", "stop"])

        // Shifted single word before a long word spanning the cut: "yes" must be kept once, never dropped.
        let shiftedBeforeLong = try runTwoWindows(
            [Word("source", 26_600, 26_800, "yes")],
            [Word("source", 26_380, 26_580, "yes"), Word("source", 26_580, 27_800, "internationalization")]
        )
        #expect(shiftedBeforeLong.map(\.text) == ["yes", "internationalization"])

        // Short word shifted 220 ms on the same side of the cut must not double (matches Android #294).
        let shiftedYeah = try runTwoWindows(
            [Word("source", 27_100, 27_220, "Yeah.")],
            [Word("source", 27_320, 27_440, "Yeah.")]
        )
        #expect(shiftedYeah.map(\.text) == ["Yeah."])

        // Phone-shifted overlapping copy >200 ms apart ("stopwatch") deduplicates once.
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
    }
}
