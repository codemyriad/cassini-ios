import Foundation
import Testing
@testable import CassiniNotebook

@Suite struct MixedScriptTranscriptTests {
    private func link(at offset: Int, in prose: AttributedString) -> URL? {
        let characters = prose.characters
        let start = characters.index(characters.startIndex, offsetBy: offset)
        return prose[start..<characters.index(after: start)].link
    }

    @Test func spacingJoinsAdjacentHanAndKanaWithoutSpacesWhileKeepingScriptBoundaries() {
        #expect(TranscriptSpacing.join(["越", "南", "一", "碗", "面。", "鸡", "肉"]) == "越南一碗面。鸡肉")
        #expect(TranscriptSpacing.join(["lunch", "越", "南", "co-working"]) == "lunch 越南 co-working")
        #expect(TranscriptSpacing.join(["刚刚,", "呃"]) == "刚刚,呃")
        #expect(TranscriptSpacing.join(["鸡", "肉", "123", "元"]) == "鸡肉 123 元")
        #expect(TranscriptSpacing.join(["ラ", "ー", "メ", "ン"]) == "ラーメン")
        #expect(TranscriptSpacing.join(["Hello", ",", "world", "!"]) == "Hello, world!")
        #expect(TranscriptSpacing.join(["越", "。", "南"]) == "越。南")
        #expect(TranscriptSpacing.join(["", "  ", "越", "\n", "南"]) == "越南")
    }

    @Test func mixedScriptParagraphSeeksHighlightsAndSearchesEveryTimedUnit() throws {
        // Synthetic mixed English–Mandarin fixture with an inline reply chip in one reading turn.
        let items: [(speaker: String, startMs: Int, endMs: Int, text: String)] = [
            ("ada", 15_408, 15_840, "lunch."),
            ("ada", 16_120, 16_280, "越"),
            ("ada", 16_280, 16_520, "南"),
            ("ada", 16_640, 16_720, "一"),
            ("ada", 16_720, 16_880, "碗"),
            ("ada", 16_880, 17_200, "面。"),
            ("ben", 17_050, 17_250, "嗯"),
            ("ada", 17_200, 17_780, "鸡"),
            ("ada", 17_780, 18_340, "肉"),
            ("ada", 18_600, 19_100, "co-working"),
        ]
        var note = TranscriptFixtures.note(
            items.map { .init($0.speaker, $0.startMs, $0.endMs, $0.text) },
            speakers: [NoteSpeaker(id: "ada", name: "Ada"), NoteSpeaker(id: "ben", name: "Ben")]
        )
        for idx in note.transcript.indices {
            note.transcript[idx].wordEndsBoundedByAudio = true
        }
        let transcript = NoteTranscripts.sealed(note)
        #expect(transcript.turns.count == 1)
        let turn = try #require(transcript.turns.first)

        // Adjacent Han units join without spaces; Latin boundaries and inline chip keep spaces.
        #expect(turn.text == "lunch. 越南一碗面。 (Ben: 嗯) 鸡肉 co-working")
        #expect(turn.copyableText == turn.text)

        // Every word's character range matches its exact text and carries its own seek link.
        let prose = turn.linkedText()
        #expect(String(prose.characters) == turn.text)
        var screen = NoteScreenState()
        for index in turn.words.indices {
            let word = turn.words[index]
            let range = turn.range(ofWord: index)
            #expect(String(Array(turn.text)[range]) == word.text)
            for offset in range {
                #expect(link(at: offset, in: prose) == URL(string: "cassini-word:\(index)"))
                #expect(turn.word(atOffset: offset) == index)
            }
            let effect = screen.wordTapped(WordRef(turnID: turn.id, index: index), in: transcript)
            #expect(effect == .seekAndPlay(word.start))
        }

        // Playback highlighting tracks each distinct Mandarin unit and English word.
        let expectedAtTimes: [(TimeInterval, String)] = [
            (15.50, "lunch."),
            (16.15, "越"),
            (16.35, "南"),
            (16.68, "一"),
            (16.80, "碗"),
            (17.00, "面。"),
            (17.60, "鸡"),
            (18.00, "肉"),
            (18.70, "co-working"),
        ]
        for (time, expectedText) in expectedAtTimes {
            let active = try #require(transcript.activeWord(at: time))
            let activeTurn = try #require(transcript.turn(active.turnID))
            #expect(activeTurn.words[active.index].text == expectedText)
            let activeProse = activeTurn.linkedText(activeWord: active.index)
            for offset in activeTurn.range(ofWord: active.index) {
                #expect(link(at: offset, in: activeProse) == nil)
            }
        }

        // In-note search finds multi-character Mandarin words across per-character timed units
        // and does not match the synthetic inline speaker label.
        for query in ["越南", "一碗面", "鸡肉", "lunch", "co-working"] {
            let hits = TranscriptSearch.matches(transcript.turns, query: query)
            #expect(hits.count == 1, "expected 1 hit for \(query)")
            if let hit = hits.first, let hitTurn = transcript.turn(hit.turnID) {
                #expect(String(Array(hitTurn.text)[hit.range]).lowercased() == query.lowercased())
            }
        }
        #expect(TranscriptSearch.matches(transcript.turns, query: "Ben").isEmpty)

        // Library search indexes the joined Mandarin text without spaces and finds prefix and interior phrases.
        let fields = SearchFields(note)
        #expect(fields.body.text == "lunch. 越南一碗面。 嗯 鸡肉 co-working")
        #expect(fields.matches(try #require(SearchQuery("越南"))))
        #expect(fields.matches(try #require(SearchQuery("一碗面"))))
        #expect(fields.matches(try #require(SearchQuery("碗面"))))
        #expect(fields.matches(try #require(SearchQuery("越南一碗面"))))
        #expect(fields.matches(try #require(SearchQuery("鸡肉"))))
        #expect(!fields.matches(try #require(SearchQuery("面碗"))))

        var libraryIndex = LibraryIndex([note])
        let interiorHit = try #require(libraryIndex.search(SearchQuery("一碗面")).first)
        let marked = try #require(interiorHit.markedSnippet)
        #expect(marked.text.contains("越南一碗面。"))
        #expect(marked.ranges.map { String(Array(marked.text)[$0]) }.joined() == "一碗面")

        let speakerHit = try #require(libraryIndex.search(SearchQuery("一碗面"), speaker: "Ada").first)
        let speakerMarked = try #require(speakerHit.markedSnippet)
        #expect(speakerMarked.text.contains("越南一碗面。"))
        #expect(speakerMarked.ranges.map { String(Array(speakerMarked.text)[$0]) }.joined() == "一碗面")
        #expect(libraryIndex.search(SearchQuery("一碗面"), speaker: "Ben").isEmpty)
        #expect(libraryIndex.search(SearchQuery("嗯"), speaker: "Ben").count == 1)
        #expect(libraryIndex.search(SearchQuery("嗯"), speaker: "Ada").isEmpty)

        // Bookmark preview at the Mandarin passage joins adjacent Han units without spaces.
        let preview = try #require(transcript.bookmarkPreview(at: 16.15))
        #expect(preview.words.contains("越南一碗面。"))
    }

    @Test func librarySearchFindsInteriorCJKPhrasesInExistingWordSeparatedTranscripts() throws {
        // Existing word-separated transcript whose words now join without spaces for display.
        var note = TranscriptFixtures.note([
            .init("ada", 1_000, 1_500, "越南"),
            .init("ada", 1_500, 2_200, "一碗面。"),
            .init("ada", 2_200, 2_800, "鸡肉"),
            .init("ben", 4_000, 4_800, "ラーメン"),
            .init("ben", 4_800, 5_400, "iPhone手机"),
        ], speakers: [NoteSpeaker(id: "ada", name: "Ada"), NoteSpeaker(id: "ben", name: "Ben")])
        for idx in note.transcript.indices {
            note.transcript[idx].wordEndsBoundedByAudio = true
        }

        // Ordinary Library search finds interior phrases, multi-term queries, kana, and mixed-script terms.
        var index = LibraryIndex([note])
        for query in ["越南", "一碗面", "碗面", "鸡肉", "一碗面 鸡肉", "ーメン", "手机", "iPhone手机", "iPh"] {
            let hits = index.search(SearchQuery(query))
            #expect(hits.count == 1, "expected ordinary Library hit for \(query)")
        }
        #expect(index.search(SearchQuery("面碗")).isEmpty)
        #expect(index.search(SearchQuery("不存在")).isEmpty)

        // Display offsets are preserved in the highlighted snippet without inserting spaces.
        let ordinaryHit = try #require(index.search(SearchQuery("一碗面")).first)
        let ordinaryMarked = try #require(ordinaryHit.markedSnippet)
        #expect(ordinaryMarked.text.hasPrefix("越南一碗面。鸡肉"))
        #expect(ordinaryMarked.ranges == [2..<3, 3..<4, 4..<5])
        #expect(ordinaryMarked.ranges.map { String(Array(ordinaryMarked.text)[$0]) }.joined() == "一碗面")

        // Speaker-filtered Library search finds interior phrases for the matching speaker only.
        let adaHit = try #require(index.search(SearchQuery("一碗面"), speaker: "Ada").first)
        let adaMarked = try #require(adaHit.markedSnippet)
        #expect(adaMarked.text == "越南一碗面。鸡肉")
        #expect(adaMarked.ranges == [2..<3, 3..<4, 4..<5])
        #expect(adaMarked.ranges.map { String(Array(adaMarked.text)[$0]) }.joined() == "一碗面")

        #expect(index.search(SearchQuery("碗面"), speaker: "Ada").count == 1)
        #expect(index.search(SearchQuery("一碗面"), speaker: "Ben").isEmpty)
        #expect(index.search(SearchQuery("ーメン"), speaker: "Ben").count == 1)
        #expect(index.search(SearchQuery("手机"), speaker: "Ben").count == 1)
        #expect(index.search(SearchQuery("手机"), speaker: "Ada").isEmpty)

        // Tokenizer splits CJK/kana units consistently while keeping combining marks attached and punctuation out.
        #expect(SearchQuery("一碗面")?.phrases == [["一", "碗", "面"]])
        #expect(SearchQuery("iPhone手机")?.phrases == [["iPhone", "手", "机"]])
        #expect(SearchQuery("か\u{3099}")?.phrases == [["か\u{3099}"]])
        #expect(SearchQuery("・") == nil)
        #expect(SearchText("あか\u{3099}い").snippet(try #require(SearchQuery("か\u{3099}")).folded, tokens: 15) == "あ\u{2}か\u{3099}\u{3}い")
    }

    @Test func existingCoarseMandarinRecordKeepsItsSpanWithoutInventingTimes() throws {
        // Legacy unpatched transcript: one 13.36 s coarse record containing Han characters.
        var note = TranscriptFixtures.note([
            .init("ada", 15_408, 15_840, "lunch."),
            .init("ada", 28_336, 41_696, "越南一碗面。鸡肉"),
            .init("ada", 42_000, 42_400, "great."),
        ], speakers: [NoteSpeaker(id: "ada", name: "Ada")])
        for idx in note.transcript.indices {
            note.transcript[idx].wordEndsBoundedByAudio = true
        }
        let transcript = NoteTranscripts.sealed(note)
        // A 12.5 s pause splits "lunch." into turn 0 and the coarse Mandarin passage + "great." into turn 1.
        #expect(transcript.turns.count == 2)
        let turn = transcript.turns[1]
        #expect(turn.words.count == 2)
        #expect(turn.words[0].text == "越南一碗面。鸡肉")
        #expect(turn.words[0].start == 28.336)
        #expect(turn.words[0].end == 41.696)

        // Every character in the coarse span seeks to the span's recorded start time.
        let prose = turn.linkedText()
        let coarseRange = turn.range(ofWord: 0)
        #expect(coarseRange.count == "越南一碗面。鸡肉".count)
        for offset in coarseRange {
            #expect(link(at: offset, in: prose) == URL(string: "cassini-word:0"))
            #expect(turn.word(atOffset: offset) == 0)
        }
        var screen = NoteScreenState()
        #expect(screen.wordTapped(WordRef(turnID: turn.id, index: 0), in: transcript) == .seekAndPlay(28.336))

        // Playback stays highlighted on the coarse span across its full duration.
        #expect(transcript.activeWord(at: 28.5) == WordRef(turnID: turn.id, index: 0))
        #expect(transcript.activeWord(at: 35.0) == WordRef(turnID: turn.id, index: 0))
        #expect(transcript.activeWord(at: 41.5) == WordRef(turnID: turn.id, index: 0))
        #expect(transcript.activeWord(at: 42.1) == WordRef(turnID: turn.id, index: 1))
    }

    @Test func spacingHandlesLongMixedScriptInputLinearly() {
        let units = (0..<50_000).map { i in
            switch i % 5 {
            case 0: "word\(i)"
            case 1: "越"
            case 2: "南"
            case 3: "面。"
            default: "鸡"
            }
        }
        let joined = TranscriptSpacing.join(units)
        #expect(joined.hasPrefix("word0 越南面。鸡 word5 越南面。鸡"))
        #expect(joined.hasSuffix("越南面。鸡"))
    }
}
