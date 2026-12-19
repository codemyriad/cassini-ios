import Foundation
import Testing
@testable import ZirmetoNotebook

struct NoteSummaryTests {
    @Test func roundTripsSummaryInNoteJSONAndPreservesLegacyCompatibility() throws {
        var note = Note(title: "Quarterly Sync")
        note.transcript = [
            TranscriptSegment(text: "We decided to ship on Friday.", start: 0, end: 5, speakerID: "s1")
        ]
        note.speakers = [NoteSpeaker(id: "s1", name: "Alice")]

        let digest = NoteSummary.transcriptDigest(for: note)
        let utc = NoteSummary.formatUtc(Date(timeIntervalSince1970: 1_765_900_000.9))
        #expect(utc.count == 20)
        #expect(utc.hasSuffix("Z"))

        let summary = NoteSummary(
            markdown: "# Meeting Summary\n\n## Overview\nShipping on Friday.\n",
            modelId: "gemma-4-e2b-it-iq4_xs@abc123",
            promptVersion: "strict-v3-act",
            generatedAtUtc: utc,
            transcriptDigest: digest
        )
        let applied = note.applySummary(summary, expectedDigest: digest)
        #expect(applied)
        #expect(note.currentSummary == summary)

        let data = try JSONEncoder().encode(note)
        let decoded = try JSONDecoder().decode(Note.self, from: data)
        #expect(decoded.summary == summary)
        #expect(decoded.currentSummary == summary)

        // Legacy note.json without summary field decodes cleanly with nil summary.
        var json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        json.removeValue(forKey: "summary")
        let legacyData = try JSONSerialization.data(withJSONObject: json)
        let legacyDecoded = try JSONDecoder().decode(Note.self, from: legacyData)
        #expect(legacyDecoded.summary == nil)
        #expect(legacyDecoded.currentSummary == nil)
    }

    @Test func digestExcludesBackgroundSpeakersAndDetectsStaleness() {
        var note = Note(title: "Design Review")
        note.speakers = [
            NoteSpeaker(id: "s1", name: "Alice"),
            NoteSpeaker(id: "s2", name: "TV", background: true),
        ]
        note.transcript = [
            TranscriptSegment(text: "Let us finalize the roadmap.", start: 0, end: 2, speakerID: "s1"),
            TranscriptSegment(text: "Background chatter.", start: 2, end: 4, speakerID: "s2"),
        ]
        #expect(NoteSummary.modelInputTranscript(for: note) == "Alice: Let us finalize the roadmap.")
        let digest1 = NoteSummary.transcriptDigest(for: note)
        #expect(digest1.count == 64)

        let summary = NoteSummary(
            markdown: "# Meeting Summary\n\n## Overview\nRoadmap finalized.",
            modelId: "gemma-4-e2b-it-iq4_xs",
            generatedAtUtc: "2026-12-17T22:00:00Z",
            transcriptDigest: digest1
        )
        let applied = note.applySummary(summary, expectedDigest: digest1)
        #expect(applied)
        #expect(note.currentSummary == summary)

        // Renaming a speaker changes the model-input transcript and invalidates the cached summary.
        note.speakers?[0].name = "Alicia"
        #expect(NoteSummary.transcriptDigest(for: note) != digest1)
        #expect(note.currentSummary == nil)

        // Stale commit with old expectedDigest is refused.
        let staleApplied = note.applySummary(summary, expectedDigest: digest1)
        #expect(!staleApplied)
    }

    @Test func trashedNoteRefusesSummaryCommit() {
        var note = Note(title: "Trashed")
        note.transcript = [TranscriptSegment(text: "Hello world", start: 0, end: 2)]
        note.trashedAt = Date()
        let digest = NoteSummary.transcriptDigest(for: note)
        let summary = NoteSummary(
            markdown: "# Meeting Summary\n\n## Overview\nHello.",
            modelId: "test",
            generatedAtUtc: "2026-12-17T22:00:00Z",
            transcriptDigest: digest
        )
        let applied = note.applySummary(summary, expectedDigest: digest)
        #expect(!applied)
        #expect(note.summary == nil)
    }
}
