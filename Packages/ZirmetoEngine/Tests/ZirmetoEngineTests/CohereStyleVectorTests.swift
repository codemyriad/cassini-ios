import Foundation
import Testing
import ZirmetoCohere
import ZirmetoCore
import ZirmetoEngine
import ZirmetoEngineTesting
import ZirmetoNotebook

/// Replay the shared style and retry suites through the same job, work folder and note stores as the app.
/// Set ZIRMETO_COHERE_TEST_ASSETS for a direct, offline decode of the pinned Stage 3 audio in every case.
@Suite struct CohereStyleVectorTests {
    private struct Rules: Decodable {
        struct Audio: Decodable { let pcmF32Sha256: String; let sampleCount: Int }
        struct Case: Decodable {
            struct Expected: Decodable {
                let showUpgrade: Bool, decoderStyle: String, word_timestamps: Bool, cacheKey: String
                let writingDown: RecordingDetails.WritingDown
            }
            let id: String, preference: TranscriptStyle?, events: [String], expected: Expected
        }
        struct Retry: Decodable {
            let prior: TranscriptStyle, requested: TranscriptStyle, outcome: String
            let expectedWords: String, expectedStyle: TranscriptStyle
        }
        let audio: Audio, model: String, styleCases: [Case], retryCases: [Retry]

        static func load() throws -> Rules {
            var root = URL(fileURLWithPath: #filePath)
            for _ in 0..<5 { root.deleteLastPathComponent() }
            let path = "Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/transcription-parity/cohere-policy-vectors.json"
            return try JSONDecoder().decode(Self.self, from: Data(contentsOf: root.appendingPathComponent(path)))
        }
    }

    private struct Speech: Transcribing {
        var text: String
        var style: TranscriptStyle
        let recognizer = SpeechRecognizer.cohereNano
        func transcribe(_ request: TranscriptionRequest,
                        events: @escaping @Sendable (TranscriptionEvent) -> Void) async throws -> TranscriptionResult {
            #expect(request.transcriptStyle == style)
            events(.progress(done: 10, total: 10))
            return .init(segments: [TranscriptSegment(text: text, start: 0, end: 10)],
                         recognitionProfile: CohereFinalProfile.default.rawValue, transcriptStyle: request.transcriptStyle)
        }
        func assetStatus(locale: Locale) async -> ModelPartStatus { .ready }
        func speechLanguages() async -> [SpeechLanguage] { [] }
        func installAssets(locale: Locale, progress: @escaping @Sendable (InstallProgress) -> Void) async throws {}
    }

    /// The controls and storage tests always run. No model or audio is downloaded into the test bundle.
    private func decode(_ style: TranscriptStyle, rules: Rules) throws -> CohereRecognizedWords {
        guard let path = ProcessInfo.processInfo.environment["ZIRMETO_COHERE_TEST_ASSETS"] else {
            return .init(text: "new", words: [.init(text: "new", startMs: 180, endMs: 800)])
        }
        let base = URL(fileURLWithPath: path)
        let data = try Data(contentsOf: base.appendingPathComponent("shared-ten.f32"))
        let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        try #require(samples.count == rules.audio.sampleCount && CohereFinal.pcmSHA256(samples) == rules.audio.pcmF32Sha256)
        let config = CohereConfig(CohereFiles(directory: base), physicalCores: 4, transcriptStyle: style)
        let decoder = try CohereDecoder(config: config, libraryURL: base.appendingPathComponent("runtime/libtranscribe.dylib"))
        return try decoder.decode(samples, language: nil)
    }

    @MainActor @Test func styleCases() async throws {
        let rules = try Rules.load()
        #expect(rules.styleCases.count == 5)
        #expect(rules.model == ModelCatalog.cohereNanoProvenanceModel)
        for row in rules.styleCases {
            let queue = try QueueHarness(recognizer: SpeechRecognizer.cohereNano.rawValue)
            defer { queue.tearDown() }
            if let preference = row.preference { queue.settings.chooseTranscriptStyle(preference) }
            let settings = try queue.reopened().settings
            settings.prepareTranscriptStyleUpgrade(hadCohere: row.events.contains("upgrade"))
            #expect(settings.transcriptStyleUpgradePending == row.expected.showUpgrade, "\(row.id)")
            if settings.transcriptStyleUpgradePending { settings.chooseTranscriptStyle(.clean) }

            let jobs = JobRepository(root: queue.root)
            let first = Job(noteID: UUID(), seq: 1, kind: .transcribe, enqueuedAt: Date(),
                            recognizer: SpeechRecognizer.cohereNano.rawValue, transcriptStyle: settings.newJobTranscriptStyle)
            try jobs.save([first])
            let cacheURL = queue.root.appendingPathComponent(CohereDiskRawCache.filename)
            var result: CohereRecognizedWords?
            for event in row.events {
                if event == "choose-clean" { settings.chooseTranscriptStyle(.clean); continue }
                if event == "pause" {
                    var paused = first
                    paused.state = .paused
                    try jobs.save([paused])
                    continue
                }
                if event == "fallback" { try FileManager.default.removeItem(at: cacheURL) }
                guard ["batch", "live", "stop", "fallback", "resume"].contains(event) else { continue }
                let job = try #require(try JobRepository(root: queue.root).load().first)
                let style = job.effectiveTranscriptStyle
                #expect("TRANSCRIBE_TRANSCRIPT_STYLE_" + style.rawValue.uppercased() == row.expected.decoderStyle)
                let key = CohereRawCacheKey(modelIdentity: rules.model, transcriptStyle: style,
                                             pcmSha256: rules.audio.pcmF32Sha256, sampleCount: rules.audio.sampleCount)
                #expect(key.digest == row.expected.cacheKey)
                let cache = CohereDiskRawCache(fileURL: cacheURL)
                var opposite = key
                opposite.transcriptStyle = style == .clean ? .verbatim : .clean
                #expect(cache.get(opposite) == nil)
                if event == "stop" || event == "resume" {
                    #expect(cache.get(key) == result)
                } else {
                    #expect(cache.get(key) == nil)
                    let words = try decode(style, rules: rules)
                    #expect(!words.partial && !words.words.isEmpty && row.expected.word_timestamps)
                    #expect(words.words.allSatisfy { $0.startMs >= 0 && $0.startMs <= $0.endMs && $0.endMs <= 10_000 })
                    cache.set(words, for: key)
                    result = words
                }
            }
            let raw = try #require(result)
            let style = first.effectiveTranscriptStyle
            let h = try await TranscriptionJobTests.Harness(duration: 10, settings: TranscriptionJobTests.OneVoice.off)
            let run = await h.run(transcriptStyle: style, using: Speech(text: raw.text, style: style))
            #expect(run.outcome == .done)
            let saved = try #require(try NoteRepository(root: h.root).load().notes.first)
            #expect(saved.recordingDetails?.writingDown == row.expected.writingDown)
            #expect(saved.versions?.last?.writingDown == row.expected.writingDown)
            if row.events.contains("choose-clean") {
                #expect(try queue.reopened().settings.newJobTranscriptStyle == .clean)
            }
        }
    }

    @Test func identicalWordsOnResumeCanBelongToANewStyle() async throws {
        let h = try await TranscriptionJobTests.Harness(duration: 10, settings: TranscriptionJobTests.OneVoice.off)
        let old = await h.run(transcriptStyle: .verbatim, using: Speech(text: "Same.", style: .verbatim))
        #expect(old.outcome == .done)
        let clean = Speech(text: "Same.", style: .clean)
        let stop = StopSignal()
        let paused = await h.run(kind: .transcribeAgain, stop: stop, using: clean, observe: { event in
            if case .namingClosed = event { stop.stop(.pause(.user)) }
        })
        #expect(paused.outcome == .paused(.user))
        let before = try #require(try NoteRepository(root: h.root).load().notes.first)
        #expect(before.recordingDetails?.writingDown?.transcriptStyle == .verbatim)
        let checkpoint = try #require(try h.files.load(h.noteID))
        #expect(checkpoint.wordsComplete && checkpoint.transcriptVersionID != nil)
        #expect(await h.run(kind: .transcribeAgain, using: clean).outcome == .done)
        let saved = try #require(try NoteRepository(root: h.root).load().notes.first)
        #expect(saved.selectedVersionID == checkpoint.transcriptVersionID)
        #expect(saved.versions?.map { $0.writingDown?.transcriptStyle } == [.verbatim, .clean])
        #expect(saved.recordingDetails?.writingDown?.transcriptStyle == .clean)
    }

    @Test func failedNoteWriteRestoresExistingProvenance() async throws {
        let h = try await TranscriptionJobTests.Harness(duration: 10, settings: TranscriptionJobTests.OneVoice.off)
        let old = await h.run(transcriptStyle: .verbatim, using: Speech(text: "Old.", style: .verbatim))
        #expect(old.outcome == .done)
        let records = try Data(contentsOf: h.provenanceFiles.url(for: h.noteID))
        let staging = h.notes.directory(for: h.noteID).appendingPathComponent(NoteRepository.metadataFilename + ".tmp")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let result = await h.run(kind: .transcribeAgain, using: Speech(text: "New.", style: .clean))
        #expect(result.outcome == .failed(.save))
        #expect(try Data(contentsOf: h.provenanceFiles.url(for: h.noteID)) == records)
        let saved = try #require(try NoteRepository(root: h.root).load().notes.first)
        #expect(saved.transcript.first?.text == "Old.")
        #expect(saved.recordingDetails?.writingDown?.transcriptStyle == .verbatim)
    }

    @Test func retryCases() async throws {
        let rules = try Rules.load()
        #expect(rules.retryCases.count == 3)
        for row in rules.retryCases {
            let h = try await TranscriptionJobTests.Harness(duration: 10, settings: TranscriptionJobTests.OneVoice.off)
            let prior = await h.run(transcriptStyle: row.prior, using: Speech(text: "prior", style: row.prior))
            #expect(prior.outcome == .done)
            let stop = StopSignal()
            if row.outcome == "failure" {
                // Force the durable sidecar write to fail before the note can be committed.
                let staging = h.provenanceFiles.url(for: h.noteID).appendingPathExtension("tmp")
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            }
            let next = await h.run(kind: .transcribeAgain, stop: stop, transcriptStyle: row.requested,
                                   using: Speech(text: "new", style: row.requested), observe: { event in
                if row.outcome == "cancel", case .namingClosed = event { stop.stop(.cancel) }
            })
            let expected: JobOutcome = row.outcome == "failure" ? .failed(.save) : row.outcome == "cancel" ? .cancelled : .done
            #expect(next.outcome == expected)
            let saved = try #require(try NoteRepository(root: h.root).load().notes.first)
            #expect(saved.transcript.first?.text == row.expectedWords)
            #expect(saved.recordingDetails?.writingDown?.transcriptStyle == row.expectedStyle)
            #expect(saved.versions?.first?.writingDown?.transcriptStyle == row.prior)
        }
    }
}
