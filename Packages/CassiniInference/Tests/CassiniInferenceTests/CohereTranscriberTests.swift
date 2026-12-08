import AVFoundation
import Foundation
import Synchronization
import Testing
import CassiniAudio
import CassiniCore
import CassiniEngine
@testable import CassiniInference
import CassiniNotebook

@Suite struct CohereTranscriberTests {
    private final class FakeCohereDecoder: CohereDecoding, @unchecked Sendable {
        let receivedThreads: Int32
        let receivedLanguage: String?
        let calls = Mutex(0)
        private let result: CohereRecognizedWords

        init(config: CohereConfig, result: CohereRecognizedWords) {
            self.receivedThreads = config.numThreads
            self.receivedLanguage = config.language
            self.result = result
        }

        func decode(_ samples: [Float], language: String?) throws -> CohereRecognizedWords {
            calls.withLock { $0 += 1 }
            return result
        }
    }

    private final class FakeDetector: SpeechDetecting, @unchecked Sendable {
        private var segments: [SpeechFeed.Segment] = []
        private var accepted = 0
        func reset() { segments = []; accepted = 0 }
        func acceptWaveform(_ window: [Float]) { accepted += window.count }
        func empty() -> Bool { segments.isEmpty }
        func front() -> SpeechFeed.Segment { segments[0] }
        func pop() { segments.removeFirst() }
        func flush() {
            if accepted > 0 {
                segments.append(SpeechFeed.Segment(0, [Float](repeating: 0.2, count: accepted)))
                accepted = 0
            }
        }
    }

    private func writeWav(to url: URL, seconds: Int, amplitude: Float = 0.25) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames = AVAudioFrameCount(seconds * 16_000)
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buf.frameLength = frames
        let ch = buf.floatChannelData![0]
        for i in 0..<Int(frames) { ch[i] = amplitude * sin(2 * Float.pi * 440 * Float(i) / 16_000) }
        try file.write(from: buf)
    }

    @Test func cohereTranscriberEmitsTenMillisecondWordsAndCapsThreads() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Install a dummy verified Cohere GGUF + NOTICE.txt (sparse file matching pinned size)
        let modelDir = ModelCatalog.cohereNano.directory(in: dir)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        let gguf = modelDir.appendingPathComponent(ModelCatalog.cohereNanoModel.name)
        FileManager.default.createFile(atPath: gguf.path, contents: nil)
        let fh = try FileHandle(forWritingTo: gguf)
        try fh.truncate(atOffset: UInt64(ModelCatalog.cohereNanoModel.size))
        try fh.close()
        try Data("notice\n".utf8).write(to: modelDir.appendingPathComponent(ModelDescriptor.noticeFile))

        let verifier = ModelVerifier { _, _, _ in ModelCatalog.cohereNanoModel.sha256 }
        verifier.markVerified(ModelCatalog.cohereNano, in: dir)

        // Write 2 seconds of 16 kHz mono WAV audio with non-zero speech-level energy so WordGate keeps words
        let wav = dir.appendingPathComponent("sample.wav")
        try writeWav(to: wav, seconds: 2, amplitude: 0.25)

        let capturedThreads = Mutex<Int32>(0)
        let runtime = CohereSpeechRuntime(
            makeDecoder: { config in
                capturedThreads.withLock { $0 = config.numThreads }
                return FakeCohereDecoder(config: config, result: CohereRecognizedWords(
                    text: "Hello, world.",
                    words: [
                        CohereRawWord(text: "Hello,", startMs: 100, endMs: 420),
                        CohereRawWord(text: "world.", startMs: 450, endMs: 890),
                    ]
                ))
            },
            makeDetector: { _ in FakeDetector() }
        )

        let transcriber = CohereTranscriber(
            models: .init(root: dir, verifier: verifier),
            runtime: runtime,
            availableMemory: { 2 << 30 },
            physicalCores: { 8 }
        )
        let request = TranscriptionRequest(url: wav, language: "en-US", resume: nil, allowDownload: false, speakers: nil)
        let result = try await transcriber.transcribe(request) { _ in }

        #expect(capturedThreads.withLock { $0 } == 4)
        let words: [TimedWord] = result.segments.flatMap(\.words)
        #expect(words.map(\.text) == ["Hello,", "world."])
        #expect(words.map { Int(($0.start * 1000).rounded()) } == [100, 450])
        #expect(words.map { Int(($0.end * 1000).rounded()) } == [420, 890])
    }

    @Test func cohereTranscriberRejectsLowMemory() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-mem-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let modelDir = ModelCatalog.cohereNano.directory(in: dir)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        let gguf = modelDir.appendingPathComponent(ModelCatalog.cohereNanoModel.name)
        FileManager.default.createFile(atPath: gguf.path, contents: nil)
        let fh = try FileHandle(forWritingTo: gguf)
        try fh.truncate(atOffset: UInt64(ModelCatalog.cohereNanoModel.size))
        try fh.close()
        try Data("notice\n".utf8).write(to: modelDir.appendingPathComponent(ModelDescriptor.noticeFile))

        let verifier = ModelVerifier { _, _, _ in ModelCatalog.cohereNanoModel.sha256 }
        verifier.markVerified(ModelCatalog.cohereNano, in: dir)

        let wav = dir.appendingPathComponent("sample.wav")
        try writeWav(to: wav, seconds: 1, amplitude: 0.25)

        let runtime = CohereSpeechRuntime(
            makeDecoder: { config in FakeCohereDecoder(config: config, result: CohereRecognizedWords(text: "", words: [])) },
            makeDetector: { _ in FakeDetector() }
        )
        let transcriber = CohereTranscriber(
            models: .init(root: dir, verifier: verifier),
            runtime: runtime,
            availableMemory: { 200 << 20 },
            physicalCores: { 4 }
        )
        let request = TranscriptionRequest(url: wav, language: "", resume: nil, allowDownload: false, speakers: nil)
        await #expect(throws: JobFailure.memory) {
            _ = try await transcriber.transcribe(request) { _ in }
        }
    }
}
