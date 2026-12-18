import ZirmetoCore
import Foundation
import ZirmetoEngineTesting
import Testing
@testable import ZirmetoEngine
@testable import ZirmetoNotebook

struct ExportServiceTests {
    private let base: URL
    private let notes: NoteStore
    private let service: ExportService
    private let texts = ExportTexts(subtitle: { _, _, _ in "8 Oct 2026, 15:10" }, emptyText: "No words", unassignedLabel: "Unknown speaker")

    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("zirmeto-export-\(UUID().uuidString)", isDirectory: true)
        notes = try NoteStore(root: base.appendingPathComponent("Notes", isDirectory: true))
        service = ExportService(notes: notes, folder: base.appendingPathComponent("tmp/Exports", isDirectory: true))
    }

    private func transcribedNote() -> Note {
        var note = Note(title: "Delivery: Thursday?", audioFilename: "audio.m4a")
        note.duration = 9.25; note.status = .ready
        note.speakers = [NoteSpeaker(id: "S1", name: "Giulia"), NoteSpeaker(id: "S2", name: "Speaker 2")]
        note.transcript = [
            TranscriptSegment(text: "So, is the delivery late?", start: 0, end: 1.5, speakerID: "S1", words: [
                .init(text: "So,", start: 0, end: 0.3), .init(text: "the", start: 0.4, end: 0.7),
                .init(text: "delivery", start: 0.8, end: 1.1), .init(text: "slips?", start: 1.2, end: 1.5)]),
            TranscriptSegment(text: "Yes, on Thursday.", start: 1.8, end: 2.9, speakerID: "S2", words: [
                .init(text: "Yes,", start: 1.8, end: 2.1), .init(text: "a", start: 2.2, end: 2.5), .init(text: "Thursday.", start: 2.6, end: 2.9)])
        ]
        return note
    }

    @Test(arguments: [NoteStatus.audioOnly, .queued, .transcribing, .failed])
    func singleAudioOnlyZirmetoFileHasAnEmptyTimedTranscript(status: NoteStatus) async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        var note = Note(title: "First run"); note.status = status
        let source = base.appendingPathComponent("source.m4a")
        try Data(ImportFixtures.m4a).write(to: source)
        let output = try await PortableExportService(audio: FakeAudioProcessing(), provenance: FakeProvenance(), unassignedLabel: "Unknown speaker")
            .export(ExportSheetState.portableSnapshot(note), original: source, playable: source, into: base, filename: "audio-only")
        let document = ZirmetoDocument.read(output)
        #expect(document.state == .ok)
        let transcript = try #require(document.selected()?.transcript)
        #expect(transcript.words.isEmpty)
    }

    @Test(arguments: [NoteStatus.queued, .transcribing, .failed])
    func archiveKeepsStoredTranscriptWhileAnotherTranscriptionIsQueuedOrFailed(status: NoteStatus) async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        var note = transcribedNote(); note.status = status
        if status == .failed { note.failure = .audio }
        let source = base.appendingPathComponent("source.m4a"), original = Data(ImportFixtures.m4a)
        try original.write(to: source)
        let portable = PortableExportService(audio: FakeAudioProcessing(), provenance: FakeProvenance(), unassignedLabel: "Unknown speaker")
        let output = try await BulkExportService(folder: base.appendingPathComponent("exports")) { snapshot, work in
            try await portable.archiveSnapshot(snapshot, original: source, playable: source, into: work)
        }.export([note])
        let zip = try ZIPArchive(url: output)
        let entry = try #require(zip.entries.first)
        #expect(entry.name.hasSuffix(".opus"))
        var bytes = Data(); try zip.read(entry, remainingBytes: 1_000_000) { bytes.append($0) }
        let document = ZirmetoDocument.read(Array(bytes))
        #expect(document.state == .ok)
        #expect(document.selected()?.transcript?.words == PortableTranscript.words(of: note))
        #expect(try Data(contentsOf: source) == original)
    }

    @Test(arguments: [NoteStatus.queued, .transcribing, .failed], [false, true])
    func singleZirmetoKeepsFinishedEditsAndVersions(status: NoteStatus, imported: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let source = base.appendingPathComponent(imported ? "source.opus" : "source.m4a")
        var note = transcribedNote()
        if imported {
            try Data(ImportFixtures.document("Imported finished words", title: note.title)).write(to: source)
            let document = try #require(PortableTranscript(ZirmetoDocument.read(source)))
            note.document = document.info; note.origin = .importedDocument
            note.transcript = document.segments; note.versions = document.versions
            note.selectedVersionID = document.selectedVersionID; note.speakers = document.speakers
        } else {
            try Data(ImportFixtures.m4a).write(to: source)
            note.saveCurrentVersion(.transcription)
        }
        let originalWords = imported ? "Imported finished words" : PortableTranscript.words(of: note).map(\.text).joined(separator: " ")
        note.transcript = [.init(text: "Hand edited finished words", start: 0, end: 2, speakerID: "S1")]
        note.saveCurrentVersion(.editedTranscript)
        note.status = status
        #expect(!ExportSheetState(note: note, jobPending: true).audioOnly)
        #expect(ExportSheetState.portableSnapshot(note) == note)
        let output = try await PortableExportService(audio: FakeAudioProcessing(), provenance: FakeProvenance(), unassignedLabel: "Unknown speaker")
            .export(ExportSheetState.portableSnapshot(note), original: source, playable: source, into: base, filename: "finished")
        let document = ZirmetoDocument.read(output)
        #expect(document.state == .ok)
        #expect(document.selected()?.transcript?.words == PortableTranscript.words(of: note))
        #expect(Set(document.variants.compactMap { $0.transcript?.words.map(\.text).joined(separator: " ") }) == [originalWords, "Hand edited finished words"])
        try await notes.save(note)
        let text = try await service.exportTranscript(note.id, format: .text, texts: texts)
        #expect(try String(contentsOf: text, encoding: .utf8).contains("Hand edited finished words"))
    }

    @Test(arguments: [TranscriptStyle.clean, .verbatim], [false, true])
    func passageEditsKeepStyleOnlyOnUnchangedWords(style: TranscriptStyle, speakerFirst: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        var note = transcribedNote()
        let profile = CohereFinalProfile.default.rawValue
        note.setWritingDown(.init(recognitionProfile: profile, transcriptStyle: style))
        note.saveCurrentVersion(.transcription)
        let decoded = try #require(note.versions?.first)
        let first = try #require(note.transcript.first)
        #expect(note.revisePassage(first, to: first, stamp: .init(date: .now)) == .unchanged)
        if speakerFirst {
            // An existing editedPassages version is updated in place on the next save.
            let moved = first.revised(text: first.text, speakerID: "S2", speakers: note.speakers ?? [])
            #expect(note.revisePassage(first, to: moved, stamp: .init(date: .now)) == .saved)
            #expect(note.versions?.last?.writingDown == decoded.writingDown)
            let stale = first.revised(text: "Outdated", speakerID: "S1", speakers: note.speakers ?? [])
            #expect(note.revisePassage(first, to: stale, stamp: .init(date: .now)) == .changed)
        }
        #expect(note.recordingDetails?.writingDown?.transcriptStyle == style)
        for text in ["A correction.", "The final correction."] {
            let passage = try #require(note.transcript.first)
            let revised = passage.revised(text: text, speakerID: passage.speakerID, speakers: note.speakers ?? [])
            #expect(note.revisePassage(passage, to: revised, stamp: .init(date: .now)) == .saved)
            #expect(note.versions?.count == 2)
            #expect(note.versions?.first == decoded)
            #expect(note.recordingDetails?.writingDown?.recognitionProfile == profile)
            #expect(note.recordingDetails?.writingDown?.transcriptStyle == nil)
            #expect(note.versions?.last?.writingDown == note.recordingDetails?.writingDown)
        }
        note = try JSONDecoder().decode(Note.self, from: JSONEncoder().encode(note))
        let edited = try #require(note.selectedVersionID)
        note.selectVersion(decoded.id)
        #expect(note.recordingDetails?.writingDown?.transcriptStyle == style)
        note.selectVersion(edited)
        #expect(DocumentInfoFacts.of(note, provenance: nil, fileBytes: nil, speechModels: [:]).transcriptStyle == nil)
        #expect(note.recordingDetails?.writingDown?.recognitionProfile == profile)

        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let source = base.appendingPathComponent("source.m4a")
        try Data(ImportFixtures.m4a).write(to: source)
        let output = try await PortableExportService(audio: FakeAudioProcessing(), provenance: FakeProvenance(), unassignedLabel: "Unknown speaker")
            .export(note, original: source, playable: source, into: base, filename: "edited")
        let imported = try #require(PortableTranscript.read(from: output))
        #expect(imported.versions.map { $0.writingDown?.transcriptStyle } == [style, nil])
        #expect(imported.selected?.writingDown?.transcriptStyle == nil)
        #expect(imported.segments.first?.text.hasPrefix("The final correction.") == true)
    }

    @Test(arguments: [NoteStatus.ready, .queued, .transcribing, .failed])
    func noSpeechCompletionStillExportsAnEmptyTranscript(status: NoteStatus) async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        var note = Note(title: "No speech")
        note.status = status
        if status != .ready { note.versions = [.init(kind: .transcription, segments: [], speakers: [])] }
        try await notes.save(note)
        let source = notes.originalAudioURL(for: note)
        try Data(ImportFixtures.m4a).write(to: source)
        #expect(!ExportSheetState(note: note, jobPending: true).audioOnly)
        _ = try await service.exportTranscript(note.id, format: .text, texts: texts)
        let portable = PortableExportService(audio: FakeAudioProcessing(), provenance: FakeProvenance(), unassignedLabel: "Unknown speaker")
        let single = try await portable.export(note, original: source, playable: source, into: base, filename: "single")
        let archive = try await portable.archiveSnapshot(note, original: source, playable: source, into: base)
        for output in [single, archive] {
            let document = ZirmetoDocument.read(output)
            #expect(document.state == .ok)
            #expect(document.selected()?.transcript?.words.isEmpty == true)
        }
    }

    @Test(arguments: [false, true])
    func emptyStyledResultSurvivesEarlierWordsAndVersionSwitching(imported: Bool) async throws {
        let h = try await TranscriptionJobTests.Harness(duration: 10, settings: TranscriptionJobTests.OneVoice.off)
        defer { try? FileManager.default.removeItem(at: h.root); try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let source = base.appendingPathComponent(imported ? "source.opus" : "source.m4a")
        if imported {
            try Data(ImportFixtures.document("Earlier", title: "Meeting")).write(to: source)
            let original = try #require(PortableTranscript.read(from: source))
            var note = ImportedNote.make(id: h.noteID, displayName: nil, fallbackTitle: "Meeting",
                                         sha256: "", importedAt: Date(), audio: .init(filename: "audio.m4a", duration: 10),
                                         document: original)
            note.duration = 10
            try await h.notes.save(note)
        } else {
            try Data(ImportFixtures.m4a).write(to: source)
            let prior = CohereStyleVectorTests.Speech(text: "Earlier", style: .verbatim)
            #expect(await h.run(transcriptStyle: .verbatim, using: prior).outcome == .done)
        }
        let clean = CohereStyleVectorTests.Speech(text: "", style: .clean)
        #expect(await h.run(kind: .transcribeAgain, using: clean).outcome == .done)
        var saved = try #require(try NoteRepository(root: h.root).load().notes.first)
        #expect(saved.transcript.isEmpty && saved.versions?.count == 2)
        let earlier = try #require(saved.versions?.first?.id)
        let portable = PortableExportService(audio: FakeAudioProcessing(), provenance: h.provenanceFiles,
                                             unassignedLabel: "Unknown speaker")
        for showEarlier in [false, true] {
            if showEarlier { saved.selectVersion(earlier) }
            #expect(!ArchiveContents.preservesOriginal(saved))
            let folder = base.appendingPathComponent("selection-\(showEarlier)")
            let single = try await portable.export(saved, original: source, playable: source, into: folder, filename: "single")
            let archive = try await portable.archiveSnapshot(saved, original: source, playable: source, into: folder)
            for output in [single, archive] {
                let result = try #require(PortableTranscript.read(from: output))
                #expect(result.selected?.segments.isEmpty == !showEarlier)
                let empty = result.versions.filter { $0.segments.isEmpty }
                #expect(empty.count == 1)
                #expect(empty.first?.writingDown?.transcriptStyle == .clean)
                #expect(empty.first?.portableID != nil)
                let words = try #require(result.versions.first { !$0.segments.isEmpty })
                #expect(words.writingDown?.transcriptStyle == (imported ? nil : .verbatim))
            }
        }
    }

    @Test(arguments: ["Same.", ""])
    func identicalWordsKeepTheSelectedVersionsEngine(_ text: String) async throws {
        let h = try await TranscriptionJobTests.Harness(duration: 10, settings: TranscriptionJobTests.OneVoice.off)
        defer { try? FileManager.default.removeItem(at: h.root); try? FileManager.default.removeItem(at: base) }
        let cohere = CohereStyleVectorTests.Speech(text: text, style: .clean)
        let apple = CohereStyleVectorTests.Speech(text: text, style: .clean, recognizer: .appleSpeech, reportsStyle: false)
        #expect(await h.run(using: cohere).outcome == .done)
        let first = try #require(await h.note()?.selectedVersionID)
        #expect(await h.run(kind: .transcribeAgain, using: apple).outcome == .done)
        var saved = try #require(try NoteRepository(root: h.root).load().notes.first)
        #expect(h.provenance(of: saved)?.engine == TranscriptProvenance.appleSpeech)
        #expect(saved.recordingDetails?.writingDown?.transcriptStyle == nil)
        saved.selectVersion(first)
        #expect(saved.recordingDetails?.writingDown?.transcriptStyle == .clean)
        #expect(h.provenance(of: saved)?.engine == TranscriptProvenance.cohereNanoEngine)

        try Data(ImportFixtures.m4a).write(to: h.audioURL)
        let output = try await PortableExportService(audio: FakeAudioProcessing(), provenance: h.provenanceFiles,
                                                     unassignedLabel: "Unknown speaker")
            .export(saved, original: h.audioURL, playable: h.audioURL, into: base, filename: "identical")
        let document = ZirmetoDocument.read(output)
        let steps = try #require(document.manifest?["provenance"]?.object?["speechToText"]?.object)
        let selected = try #require(document.defaultId)
        #expect(document.transcriptStyles[Data(selected.utf8)] == .clean)
        #expect(steps[selected]?.object?["engine"]?.string == TranscriptProvenance.cohereNanoEngine)
        if !text.isEmpty {
            let other = try #require(document.variants.first { $0.id != selected })
            #expect(document.transcriptStyles[Data(other.id.utf8)] == nil)
            #expect(steps[other.id]?.object?["engine"]?.string == TranscriptProvenance.appleSpeech)

            let passage = try #require(saved.transcript.first)
            saved.addSpeaker(id: "guest", name: "Guest")
            let corrected = passage.revised(text: text, speakerID: "guest", speakers: saved.speakers ?? [])
            #expect(saved.revisePassage(passage, to: corrected, stamp: VersionStamp(date: Date())) == .saved)
            #expect(h.provenance(of: saved)?.engine == TranscriptProvenance.cohereNanoEngine)
        }
    }

    @Test func oldUnkeyedRunSurvivesNewIdenticalWordsWithoutAttributingEdits() async throws {
        let h = try await TranscriptionJobTests.Harness(duration: 10, settings: TranscriptionJobTests.OneVoice.off)
        defer { try? FileManager.default.removeItem(at: h.root); try? FileManager.default.removeItem(at: base) }
        var old = try #require(await h.note())
        old.transcript = [TranscriptSegment(text: "Same.", start: 0, end: 10)]
        old.saveCurrentVersion(.transcription)
        let earlier = try #require(old.selectedVersionID)
        let legacy = ProvenanceRecord(provenance: TranscriptProvenance(language: "it", inferenceMs: 42, resumedFromMs: 0),
                                      transcript: old.transcript)
        try await h.notes.save(old)
        try h.provenanceFiles.save(legacy, for: old.id)
        #expect(h.provenance(of: old)?.inferenceMs == 42)

        let cohere = CohereStyleVectorTests.Speech(text: "Same.", style: .clean)
        #expect(await h.run(kind: .transcribeAgain, using: cohere).outcome == .done)
        var saved = try #require(await h.note())
        let newer = try #require(saved.selectedVersionID)
        #expect(h.provenance(of: saved)?.engine == TranscriptProvenance.cohereNanoEngine)
        saved.selectVersion(earlier)
        #expect(h.provenance(of: saved)?.inferenceMs == 42)
        saved.selectVersion(newer)
        var unknown = saved
        unknown.selectedVersionID = UUID()
        #expect(h.provenance(of: unknown) == nil)
        let original = try #require(saved.transcript.first)
        let edited = original.revised(text: "Edited.", speakerID: original.speakerID, speakers: saved.speakers ?? [])
        let unrelated = ProvenanceRecord(provenance: legacy.provenance, transcript: [edited])
        try h.provenanceFiles.save(unrelated, for: saved.id)
        var changed = saved
        changed.transcript = [edited]
        #expect(h.provenance(of: changed) == nil)
        #expect(saved.revisePassage(original, to: edited, stamp: VersionStamp(date: Date())) == .saved)
        #expect(h.provenance(of: saved) == nil)
    }

    @Test func emptyStyledResultsWithIdenticalPayloadsKeepDistinctStyles() async throws {
        let h = try await TranscriptionJobTests.Harness(duration: 10, settings: TranscriptionJobTests.OneVoice.off)
        defer { try? FileManager.default.removeItem(at: h.root); try? FileManager.default.removeItem(at: base) }
        for style in [TranscriptStyle.verbatim, .clean] {
            let speech = CohereStyleVectorTests.Speech(text: "", style: style)
            #expect(await h.run(transcriptStyle: style, using: speech).outcome == .done)
        }
        let saved = try #require(try NoteRepository(root: h.root).load().notes.first)
        #expect(Set((saved.versions ?? []).map(\.id)).count == 2)
        try Data(ImportFixtures.m4a).write(to: h.audioURL)
        let output = try await PortableExportService(audio: FakeAudioProcessing(), provenance: h.provenanceFiles,
                                                     unassignedLabel: "Unknown speaker")
            .export(saved, original: h.audioURL, playable: h.audioURL, into: base, filename: "empty")
        let result = try #require(PortableTranscript.read(from: output))
        #expect(Set(result.versions.compactMap(\.portableID)).count == 2)
        #expect(result.versions.map { $0.writingDown?.transcriptStyle } == [.verbatim, .clean])
        #expect(result.selected?.writingDown?.transcriptStyle == .clean)

        // A reimport can switch between two empty, verified variants without changing the displayed text.
        var imported = ImportedNote.make(id: UUID(), displayName: nil, fallbackTitle: "Two silent results",
            sha256: "", importedAt: Date(), audio: .init(filename: "empty.opus", duration: 10), document: result)
        let earlier = try #require(imported.versions?.first { $0.writingDown?.transcriptStyle == .verbatim })
        let service = PortableExportService(audio: FakeAudioProcessing(), provenance: FakeProvenance(),
                                            unassignedLabel: "Unknown speaker")
        for selected in [TranscriptStyle.clean, .verbatim] {
            if selected == .verbatim { imported.selectVersion(earlier.id) }
            #expect(imported.showsStyledNoSpeechResult)
            let folder = base.appendingPathComponent("archive-\(selected)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let archive = try await service.archiveSnapshot(imported, original: output, playable: output, into: folder)
            if selected == .clean { #expect(try Data(contentsOf: archive) == Data(contentsOf: output)) }
            let reopened = try #require(PortableTranscript.read(from: archive))
            #expect(reopened.selected?.writingDown?.transcriptStyle == selected)
            #expect(Set(reopened.versions.compactMap { $0.writingDown?.transcriptStyle }) == [.clean, .verbatim])
        }
    }

    @Test func emptyTranscriptWithoutAVersionCannotClaimAStyle() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        var note = Note(title: "No saved result")
        note.status = .ready
        note.setWritingDown(.init(transcriptStyle: .clean))
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let source = base.appendingPathComponent("source.m4a")
        try Data(ImportFixtures.m4a).write(to: source)
        let output = try await PortableExportService(audio: FakeAudioProcessing(), provenance: FakeProvenance(),
                                                     unassignedLabel: "Unknown speaker")
            .export(note, original: source, playable: source, into: base, filename: "empty")
        let result = try #require(PortableTranscript.read(from: output))
        #expect(result.selected?.writingDown?.transcriptStyle == nil)
        let imported = ImportedNote.make(id: UUID(), displayName: nil, fallbackTitle: "Audio", sha256: "", importedAt: Date(),
                                         audio: .init(filename: "empty.opus", duration: 10), document: result)
        #expect(!ImportedNote.wantsTranscription(imported))
        #expect(NoteMode.of(imported, job: nil) == .audioOnly)
        #expect(TranscribeRow.of(imported, job: nil) == .transcribe)
        let unstyled = TranscriptVersion(kind: .transcription, segments: [], speakers: [])
        note.versions = [unstyled]
        note.selectedVersionID = unstyled.id
        #expect(!note.showsStyledNoSpeechResult)
    }

    @Test(arguments: [DocumentState.ok, .staleAudio, .unverified, .unknownFormat])
    func emptyImportedStyleRequiresItsVerifiedVariant(_ state: DocumentState) async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let earlier = try ImportFixtures.documentWithPrivateData()
        let styled = try ZirmetoDocument.create(earlier, transcript: Transcript([]), title: "Two", processing: JSONObject(),
                                                existing: ZirmetoDocument.read(earlier), transcriptStyle: .verbatim)
        let bytes: [UInt8]
        switch state {
        case .ok: bytes = styled
        case .staleAudio: bytes = try ImportFixtures.staleTwin(styled)
        case .unverified: bytes = try ImportFixtures.unverifiedTwin(styled)
        case .unknownFormat:
            let comments = ZirmetoDocument.read(styled).comments.map {
                $0.hasPrefix("CASSINI_FORMAT=") ? "CASSINI_FORMAT=org.cassini.portable-meeting/2" : $0
            }
            bytes = try OggOpus.mux(OggOpus.read(styled), tags: ZirmetoDocument.tagsPacket(comments))
        default: throw CancellationError()
        }
        let source = base.appendingPathComponent("source.opus")
        try Data(bytes).write(to: source)
        let imported = try #require(PortableTranscript.read(from: source))
        try #require(imported.state == state)
        var note = ImportedNote.make(id: UUID(), displayName: nil, fallbackTitle: "Two", sha256: "", importedAt: Date(),
                                     audio: .init(filename: "source.opus", duration: 10), document: imported)
        #expect(note.showsStyledNoSpeechResult == (state == .ok))
        #expect(ImportedNote.wantsTranscription(note) == (state == .staleAudio || state == .unverified),
                "Only a verified no-speech result can suppress automatic transcription of a supported format")
        let service = PortableExportService(audio: FakeAudioProcessing(), provenance: FakeProvenance(),
                                            unassignedLabel: "Unknown speaker")
        if state == .ok {
            let copy = try await service.export(note, original: source, playable: source, into: base, filename: "verified")
            #expect(PortableTranscript.read(from: copy)?.selected?.writingDown?.transcriptStyle == .verbatim)
            let index = try #require(note.shownVersionIndex)
            note.versions?[index].writingDown = .init(transcriptStyle: .clean)
            note.setWritingDown(.init(transcriptStyle: .clean))
            let changed = try await service.export(note, original: source, playable: source, into: base, filename: "changed")
            #expect(PortableTranscript.read(from: changed)?.selected?.writingDown?.transcriptStyle == nil)
        } else {
            note.saveTranscriptionVersion(id: UUID(), date: Date(), writingDown: .init(transcriptStyle: .clean))
            let single = try await service.export(note, original: source, playable: source, into: base, filename: "single")
            let archive = try await service.archiveSnapshot(note, original: source, playable: source, into: base)
            #expect(try Data(contentsOf: single) == Data(bytes))
            #expect(try Data(contentsOf: archive) == Data(bytes))
        }
        #expect(try Data(contentsOf: source) == Data(bytes))
    }

    @Test(arguments: [DocumentState.invalidMetadata, .unreadable])
    func archivePreservesTheNonOKOriginalWithoutResigningLocalWords(state: DocumentState) async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let bytes = try ImportFixtures.document("Old words", title: "Old title")
        let comments = ZirmetoDocument.read(bytes).comments.map { $0.hasPrefix("CASSINI_PROFILE=") ? "CASSINI_PROFILE=other" : $0 }
        let broken = Data(try OggOpus.mux(OggOpus.read(bytes), tags: ZirmetoDocument.tagsPacket(comments)))
        let original = base.appendingPathComponent("broken.opus")
        try broken.write(to: original)
        #expect(ZirmetoDocument.read(original).state == .invalidMetadata)
        var note = Note(title: "Edited local title", audioFilename: "broken.opus")
        note.document = DocumentInfo(state: state)
        note.origin = .importedDocument
        note.transcript = [.init(text: "Edited local words", start: 0, end: 1, speakerID: "a")]
        note.speakers = [.init(id: "a", name: "Edited speaker")]
        note.saveCurrentVersion(.editedTranscript)
        let output = try await PortableExportService(audio: FakeAudioProcessing(), provenance: FakeProvenance(), unassignedLabel: "Unknown speaker")
            .archiveSnapshot(note, original: original, playable: original, into: base)
        let document = ZirmetoDocument.read(output)
        #expect(try Data(contentsOf: output) == broken, "Local words cannot authenticate a non-OK original")
        #expect(document.state == .invalidMetadata)
        #expect(document.comments == ZirmetoDocument.read(original).comments)
        #expect(note.title == "Edited local title")
        #expect(note.transcript.map(\.text) == ["Edited local words"], "The on-device transcript stays available")
        #expect(note.speakers?.first?.name == "Edited speaker")
        #expect(note.versions?.first?.segments == note.transcript)
        #expect(try Data(contentsOf: original) == broken)
    }

    @Test func archiveCopiesRenamedZeroWordDocumentWithoutSealing() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let bytes = Data(try ZirmetoDocument.create(ImportFixtures.opus(packets: 100), transcript: Transcript([]),
                                                  title: "Original title", processing: JSONObject()))
        let original = base.appendingPathComponent("empty.opus")
        try bytes.write(to: original)
        #expect(ZirmetoDocument.read(original).state == .ok)
        var note = Note(title: "Renamed title", audioFilename: "empty.opus")
        note.document = DocumentInfo(state: .ok)
        note.origin = .importedDocument
        let output = try await PortableExportService(audio: FakeAudioProcessing(), provenance: FakeProvenance(), unassignedLabel: "Unknown speaker")
            .archiveSnapshot(note, original: original, playable: original, into: base)
        #expect(try Data(contentsOf: output) == bytes)
        #expect(try Data(contentsOf: original) == bytes)
    }

    @Test func archiveUsesLastLocalVersionAfterANoSpeechResult() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let original = base.appendingPathComponent("source.m4a")
        let bytes = Data(ImportFixtures.m4a)
        try bytes.write(to: original)
        var note = Note(title: "No speech on the latest pass", audioFilename: "source.m4a")
        note.versions = [TranscriptVersion(kind: .transcription, segments: [.init(text: "Earlier local", start: 0, end: 1)], speakers: []),
                         TranscriptVersion(kind: .editedTranscript, segments: [.init(text: "Latest local", start: 0, end: 1, speakerID: "a")],
                                           speakers: [.init(id: "a", name: "Ada")], language: "fr")]
        #expect(note.transcript.isEmpty && note.selectedVersionID == nil)
        let output = try await PortableExportService(audio: FakeAudioProcessing(), provenance: FakeProvenance(), unassignedLabel: "Unknown speaker")
            .archiveSnapshot(note, original: original, playable: original, into: base)
        let document = ZirmetoDocument.read(output)
        #expect(document.state == .ok)
        #expect(document.selected()?.transcript?.words.map(\.text) == ["Latest", "local"])
        #expect(document.selected()?.transcript?.language == "fr")
        #expect(document.speakerLabel("a") == "Ada")
        #expect(Set(document.variants.compactMap { $0.transcript?.words.map(\.text).joined(separator: " ") }) == ["Earlier local", "Latest local"])
        #expect(try Data(contentsOf: original) == bytes)
    }

    @Test func archiveCopiesRenamedImportedEmptyDefaultWithEarlierWords() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let first = try ImportFixtures.document("Earlier imported words", title: "Original")
        let bytes = Data(try ZirmetoDocument.create(first, transcript: Transcript([]), title: "Original", processing: JSONObject(), existing: ZirmetoDocument.read(first)))
        let original = base.appendingPathComponent("empty-default.opus")
        try bytes.write(to: original)
        let document = ZirmetoDocument.read(original)
        #expect(document.state == .ok && document.variants.count == 2)
        #expect(document.selected()?.transcript?.words.isEmpty == true)
        let imported = try #require(PortableTranscript(document))
        var note = Note(title: "Renamed imported document", audioFilename: "empty-default.opus")
        note.document = DocumentInfo(state: .ok); note.origin = .importedDocument
        note.versions = imported.versions; note.selectedVersionID = imported.selectedVersionID
        note.speakers = imported.speakers; note.language = imported.language
        #expect(imported.segments.isEmpty)
        #expect(note.versions?.contains { !$0.segments.isEmpty } == true)
        let output = try await PortableExportService(audio: FakeAudioProcessing(), provenance: FakeProvenance(), unassignedLabel: "Unknown speaker")
            .archiveSnapshot(note, original: original, playable: original, into: base)
        #expect(try Data(contentsOf: output) == bytes)
    }

    @Test func archiveSnapshotRoundTripsUserSetDateForAudioOnlyMeeting() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let source = base.appendingPathComponent("source.m4a")
        let original = Data(ImportFixtures.m4a)
        try original.write(to: source)

        let cet = try #require(TimeZone(secondsFromGMT: 3600))
        let chosen = try #require(ZirmetoDocument.parseInstant("2026-11-23T13:36:00Z"))
        var note = Note(title: "Audio only dated", audioFilename: "source.m4a")
        note.status = .audioOnly
        SetMeetingDate.apply(date: chosen, timeZone: cet, to: &note)

        let portable = PortableExportService(audio: FakeAudioProcessing(), provenance: FakeProvenance(), unassignedLabel: "Unknown speaker")
        let zipURL = try await BulkExportService(folder: base.appendingPathComponent("exports")) { snapshot, work in
            try await portable.archiveSnapshot(snapshot, original: source, playable: source, into: work)
        }.export([note])

        let zip = try ZIPArchive(url: zipURL)
        let entry = try #require(zip.entries.first)
        #expect(entry.name.hasSuffix(".opus"))
        var bytes = Data(); try zip.read(entry, remainingBytes: 1_000_000) { bytes.append($0) }
        #expect(bytes != original)
        let document = ZirmetoDocument.read(Array(bytes))
        #expect(document.state == .ok)
        let restored = try #require(PortableTranscript(document))
        #expect(restored.meetingTime == .instant(chosen))
        #expect(restored.userStartedAt == "2026-11-23T14:36:00+01:00")
    }

    @Test func archiveSnapshotRoundTripsUserSetDateForImportedEmptyTranscriptDocument() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let originalDate = try #require(ZirmetoDocument.parseInstant("2026-11-20T10:00:00Z"))
        let originalBytes = Data(try ZirmetoDocument.create(
            ImportFixtures.opus(packets: 100),
            transcript: Transcript([]),
            title: "Empty imported",
            processing: JSONObject(),
            recordedAt: originalDate
        ))
        let original = base.appendingPathComponent("empty.opus")
        try originalBytes.write(to: original)
        let imported = try #require(PortableTranscript(ZirmetoDocument.read(original)))
        #expect(imported.segments.isEmpty)

        var note = ImportedNote.make(
            id: UUID(), displayName: nil, fallbackTitle: "Import", sha256: "hash",
            importedAt: originalDate,
            audio: ImportedAudio(filename: "empty.opus", originalFilename: "empty.opus", duration: 1),
            document: imported
        )
        let cet = try #require(TimeZone(secondsFromGMT: 3600))
        let chosen = try #require(ZirmetoDocument.parseInstant("2026-11-23T13:36:00Z"))
        SetMeetingDate.apply(date: chosen, timeZone: cet, to: &note)

        let portable = PortableExportService(audio: FakeAudioProcessing(), provenance: FakeProvenance(), unassignedLabel: "Unknown speaker")
        let zipURL = try await BulkExportService(folder: base.appendingPathComponent("exports")) { snapshot, work in
            try await portable.archiveSnapshot(snapshot, original: original, playable: original, into: work)
        }.export([note])

        let zip = try ZIPArchive(url: zipURL)
        let entry = try #require(zip.entries.first)
        #expect(entry.name.hasSuffix(".opus"))
        var archivedBytes = Data(); try zip.read(entry, remainingBytes: 1_000_000) { archivedBytes.append($0) }
        #expect(archivedBytes != originalBytes)
        let document = ZirmetoDocument.read(Array(archivedBytes))
        #expect(document.state == .ok)
        let restored = try #require(PortableTranscript(document))
        #expect(restored.meetingTime == .instant(chosen))
        #expect(restored.userStartedAt == "2026-11-23T14:36:00+01:00")

        // A clean re-import of that dated empty document still deduplicates by copying original bytes.
        let datedURL = base.appendingPathComponent("dated.opus")
        try archivedBytes.write(to: datedURL)
        let cleanNote = ImportedNote.make(
            id: UUID(), displayName: nil, fallbackTitle: "Import", sha256: "hash2",
            importedAt: originalDate,
            audio: ImportedAudio(filename: "dated.opus", originalFilename: "dated.opus", duration: 1),
            document: restored
        )
        let dedupDir = base.appendingPathComponent("dedup", isDirectory: true)
        try FileManager.default.createDirectory(at: dedupDir, withIntermediateDirectories: true)
        let dedupOutput = try await portable.archiveSnapshot(cleanNote, original: datedURL, playable: datedURL, into: dedupDir)
        #expect(try Data(contentsOf: dedupOutput) == archivedBytes)
    }

    @Test func archiveSnapshotDropsDeletedMomentsOnEmptyTranscriptDocument() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let originalDate = try #require(ZirmetoDocument.parseInstant("2026-11-20T10:00:00Z"))
        let momentObj = JSONObject([
            ("id", .string("10000000-0000-4000-8000-000000000099")),
            ("atMs", .int(4500)),
            ("label", .string("Decision")),
        ])
        let originalBytes = Data(try ZirmetoDocument.create(
            ImportFixtures.opus(packets: 100),
            transcript: Transcript([]),
            title: "Empty with moment",
            processing: JSONObject(),
            recordedAt: originalDate,
            moments: [momentObj]
        ))
        let original = base.appendingPathComponent("empty-moment.opus")
        try originalBytes.write(to: original)
        let imported = try #require(PortableTranscript.read(from: original))
        #expect(imported.segments.isEmpty)
        #expect(imported.moments.count == 1)

        var note = ImportedNote.make(
            id: UUID(), displayName: nil, fallbackTitle: "Import", sha256: "hash-moment",
            importedAt: originalDate,
            audio: ImportedAudio(filename: "empty-moment.opus", originalFilename: "empty-moment.opus", duration: 10),
            document: imported
        )
        #expect(note.userStartedAt == nil)
        #expect(note.bookmarks.count == 1)

        // Clean note still deduplicates by copying original bytes.
        let portable = PortableExportService(audio: FakeAudioProcessing(), provenance: FakeProvenance(), unassignedLabel: "Unknown speaker")
        let cleanDir = base.appendingPathComponent("clean", isDirectory: true)
        try FileManager.default.createDirectory(at: cleanDir, withIntermediateDirectories: true)
        let cleanOutput = try await portable.archiveSnapshot(note, original: original, playable: original, into: cleanDir)
        #expect(try Data(contentsOf: cleanOutput) == originalBytes)

        // Remove the final moment and export a Library ZIP.
        note.removeBookmark(note.bookmarks[0].id)
        #expect(note.bookmarks.isEmpty)

        let zipURL = try await BulkExportService(folder: base.appendingPathComponent("exports")) { snapshot, work in
            try await portable.archiveSnapshot(snapshot, original: original, playable: original, into: work)
        }.export([note])

        let zip = try ZIPArchive(url: zipURL)
        let entry = try #require(zip.entries.first)
        #expect(entry.name.hasSuffix(".opus"))
        var archivedBytes = Data(); try zip.read(entry, remainingBytes: 1_000_000) { archivedBytes.append($0) }
        #expect(archivedBytes != originalBytes, "Clearing the final moment must rewrite the document rather than copying original bytes")

        let archivedURL = base.appendingPathComponent("archived.opus")
        try archivedBytes.write(to: archivedURL)
        let reimported = try #require(PortableTranscript.read(from: archivedURL))
        #expect(reimported.state == .ok)
        #expect(reimported.moments.isEmpty, "Deleted moments must not be resurrected on reimport")
        let restoredNote = ImportedNote.make(
            id: UUID(), displayName: nil, fallbackTitle: "Import", sha256: "hash-restored",
            importedAt: originalDate,
            audio: ImportedAudio(filename: "archived.opus", originalFilename: "archived.opus", duration: 10),
            document: reimported
        )
        #expect(restoredNote.bookmarks.isEmpty)
    }

    // ports: DocumentRepositoryTest#exportsEqualTheExpectedBytes
    @Test func exportsEqualTheExpectedBytes() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let note = transcribedNote()
        try await notes.save(note)
        try Data([7, 8, 9]).write(to: notes.originalAudioURL(for: note))
        let copy = try await service.copyAudio(note.id)
        #expect(copy.lastPathComponent == "Delivery_ Thursday_.m4a")
        #expect(try Data(contentsOf: copy) == Data([7, 8, 9]))
        await service.discard(copy).value
        let cases: [(TranscriptFormat, String)] = [
            (.text, "Giulia · 00:00:00\nSo, the delivery slips?\n\nSpeaker 2 · 00:00:01\nYes, a Thursday.\n"),
            (.subtitles, "1\n00:00:00,000 --> 00:00:01,500\nGiulia: So, the delivery slips?\n\n2\n00:00:01,800 --> 00:00:02,900\nSpeaker 2: Yes, a Thursday.\n"),
            (.webVTT, "WEBVTT\n\n00:00:00.000 --> 00:00:01.500\n<v Giulia>So, the delivery slips?</v>\n\n00:00:01.800 --> 00:00:02.900\n<v Speaker 2>Yes, a Thursday.</v>\n")
        ]
        for (format, text) in cases {
            let url = try await service.exportTranscript(note.id, format: format, texts: texts)
            #expect(url.lastPathComponent == "Delivery_ Thursday_.\(format.fileExtension)")
            #expect(try Data(contentsOf: url) == Data(text.utf8), "\(format)")
            await service.discard(url).value
            #expect(!FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path))
        }
        #expect(!FileManager.default.fileExists(atPath: service.folder.path), "tmp/Exports is cleaned")
    }

    // ports: DocumentRepositoryTest#aPlainNoteExportsItsAudioButNoTranscript
    @Test func aPlainNoteExportsItsAudioButNoTranscript() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let note = Note(title: "Solo audio", audioFilename: "source.mp3")
        try await notes.save(note)
        let audio = notes.originalAudioURL(for: note)
        try Data([1, 2, 3]).write(to: audio)
        let copy = try await service.copyAudio(note.id)
        #expect(copy.lastPathComponent == "Solo audio.mp3")
        #expect(try Data(contentsOf: copy) == Data([1, 2, 3]))
        #expect(copy != audio, "the note's own file is never shared in place")
        await service.discard(copy).value
        #expect(FileManager.default.fileExists(atPath: audio.path))

        await #expect(throws: ExportError.notAvailable(.afterTranscription)) {
            try await service.exportTranscript(note.id, format: .text, texts: texts)
        }
        await service.discard(audio).value
        #expect(try Data(contentsOf: audio) == Data([1, 2, 3]), "discard never touches a note's own files")
        #expect(!FileManager.default.fileExists(atPath: service.folder.path))
    }

    @Test func unreadableDocumentsAndMissingNotesOrVersionsExportNothing() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        var note = transcribedNote()
        note.document = DocumentInfo(state: .unknownFormat)
        try await notes.save(note)
        await #expect(throws: ExportError.notAvailable(.notReadable)) {
            try await service.exportTranscript(note.id, format: .subtitles, texts: texts)
        }
        await #expect(throws: ExportError.noNote) { try await service.exportTranscript(UUID(), format: .text, texts: texts) }
        let readable = transcribedNote()
        try await notes.save(readable)
        await #expect(throws: ExportError.noNote) {
            try await service.exportTranscript(readable.id, format: .text, version: UUID(), texts: texts)
        }
    }

    @Test func aVersionExportsItsOwnTranscript() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        var note = transcribedNote()
        let older = TranscriptVersion(kind: .previous, segments: [TranscriptSegment(text: "Prima", start: 0, end: 1, speakerID: "S1")],
                                      speakers: [NoteSpeaker(id: "S1", name: "Giulia")])
        note.versions = [older]
        try await notes.save(note)
        let url = try await service.exportTranscript(note.id, format: .subtitles, version: older.id, texts: texts)
        #expect(try String(contentsOf: url, encoding: .utf8) == "1\n00:00:00,000 --> 00:00:01,000\nGiulia: Prima\n")
    }

    @Test func theSweepKeepsEveryNoteAndClearsWaitingExports() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let note = transcribedNote()
        try await notes.save(note)
        let url = try await service.exportTranscript(note.id, format: .text, texts: texts)
        let report = await service.sweep(now: Date().addingTimeInterval(2 * 60 * 60))
        #expect(report.deleted.map(\.lastPathComponent) == ["Exports"])
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(FileManager.default.fileExists(atPath: notes.directory(for: note.id).path))
    }

    @Test func theSweepAfterLoadingRemovesAnOrphanFolderAndKeepsADamagedNote() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let files = FileManager.default
        let orphan = notes.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: orphan, withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: orphan.appendingPathComponent("source.tmp"))
        let damaged = notes.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: damaged, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: damaged.appendingPathComponent("note.json"))
        try Data("partial".utf8).write(to: damaged.appendingPathComponent("note.json.tmp"))
        let report = try await notes.load()
        #expect(report.unreadable.count == 2, "both folders load as unreadable")

        let swept = await service.sweep(now: Date().addingTimeInterval(2 * 60 * 60))

        #expect(!files.fileExists(atPath: orphan.path), "a folder with nothing but stale temporary files goes")
        #expect(files.fileExists(atPath: damaged.appendingPathComponent("note.json").path), "a damaged note stays")
        #expect(!files.fileExists(atPath: damaged.appendingPathComponent("note.json.tmp").path))
        #expect(swept.deleted.map(\.lastPathComponent).contains(orphan.lastPathComponent))
    }

    @Test func discardingAnExportKeepsAnotherExportsFolder() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let note = transcribedNote()
        try await notes.save(note)
        let first = try await service.exportTranscript(note.id, format: .text, texts: texts)
        let second = try service.newFolder()
        await service.discard(first).value
        await service.discard(first).value
        #expect(!FileManager.default.fileExists(atPath: first.deletingLastPathComponent().path))
        #expect(FileManager.default.fileExists(atPath: second.path), "an export still being made keeps its folder")
        await service.discardFolder(second).value
        #expect(!FileManager.default.fileExists(atPath: service.folder.path))
    }
}
