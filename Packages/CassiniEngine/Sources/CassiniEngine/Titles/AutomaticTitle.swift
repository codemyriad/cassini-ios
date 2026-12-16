import CassiniNotebook

/// The draft title a finished transcription gives its note, saved together with the words.
enum AutomaticTitle {
    /// Nil when nothing recurs or the words are in a language whose filler `RecurringTopicTitle` does not know. `language`
    /// is the run's tag. A recognizer that does not say (`und`) has its words counted, and they are drafted only when
    /// enough of them are English or Italian filler.
    static func draft(for segments: [TranscriptSegment], language: String) -> String? {
        let passages = segments.lazy.map(\.text)
        guard RecurringTopicTitle.supports(language: language)
            || (RecurringTopicTitle.isUndetermined(language: language) && RecurringTopicTitle.hasKnownFiller(passages: passages))
        else { return nil }
        return RecurringTopicTitle.draft(passages: passages)
    }
}
