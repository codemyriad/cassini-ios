import CassiniNotebook

/// The draft title a finished transcription gives its note, saved together with the words.
enum AutomaticTitle {
    /// Enough text for `detectLanguage`, which reads 5,000 words.
    private static let detectionBytes = 40_000

    /// Nil when nothing recurs or the words are in a language whose filler `RecurringTopicTitle` does not know. `language`
    /// is the run's tag; a recognizer that does not say (`und`) has its words looked at, and unclear ones are drafted:
    /// people mixing English and Italian read as unclear.
    static func draft(for segments: [TranscriptSegment], language: String) -> String? {
        if let known = TranscriptLanguage.known(language) ?? detected(in: segments),
           !RecurringTopicTitle.supports(language: known) { return nil }
        return RecurringTopicTitle.draft(passages: segments.lazy.map(\.text))
    }

    private static func detected(in segments: [TranscriptSegment]) -> String? {
        var sample = ""
        for segment in segments {
            sample += segment.text + "\n"
            if sample.utf8.count >= detectionBytes { break }
        }
        return LocalLLMSummaryPrompt.detectLanguage(from: sample)
    }
}
