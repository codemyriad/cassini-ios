@testable import ZirmetoCore
import Testing

@Suite struct TranscriptTests {
    // ports: TranscriptTest#sessionRoundTripPreservesLanguageAndOverlappingTurnOrder
    @Test func sessionRoundTripPreservesLanguageAndOverlappingTurnOrder() throws {
        let original = Transcript([Word("a", 2000, 2500, "why?"), Word("b", 1000, 2200, "Hello.")], language: "it")
        #expect(try Transcript.fromJSON(original.json()) == original)
    }

    // ports: TranscriptTest#restoredBodyTreatsNullItemsAsEmptyWithoutAssumingALanguage
    @Test func restoredBodyTreatsNullItemsAsEmptyWithoutAssumingALanguage() throws {
        let restored = try Transcript.fromJSON(#"{"format":"cassini.words.v1","items":null,"wordCount":0,"futureHint":true}"#)
        #expect(restored.words.isEmpty)
        #expect(restored.language == "")
    }

    // ports: TranscriptTest#rejectsCorruptPersistedWordExtents
    @Test func rejectsCorruptPersistedWordExtents() {
        #expect(throws: ZirmetoError.self) {
            try Transcript.fromJSON(#"{"format":"cassini.words.v1","items":[{"speaker":"a","startMs":900,"endMs":100,"text":"hello"}]}"#)
        }
    }

    // ports: TranscriptTest#italianPiecesAndDelayedPunctuationKeepAcousticExtent
    @Test func italianPiecesAndDelayedPunctuationKeepAcousticExtent() throws {
        let transcript = try Transcript.fromTokens(["▁C", "iao", ",", "▁per", "ché", "?", "▁Sì", "."],
                                                   timestamps: [0.1, 0.2, 1.5, 1.5, 1.6, 3, 3, 5],
                                                   durations: [0.1, 0.1, 0, 0.1, 0.2, 0, 0.2, 0])
        #expect(transcript.words.map(\.text) == ["Ciao,", "perché?", "Sì."])
        #expect(transcript.words.map(\.startMs) == [100, 1500, 3000])
        #expect(transcript.words.map(\.endMs) == [300, 1800, 3200])
        let json = try JSON.parseObject(transcript.json())
        #expect(json["format"] == .string("cassini.words.v1"))
        // Speech recognition does not report a language; the format reads an absent one as "nobody said".
        #expect(!json.has("language"))
        #expect(try json.number("wordCount") == 3)
        #expect(try json.array("items")[1].object?["text"] == .string("perché?"))
    }

    // ports: TranscriptTest#blankBoundaryAndApostropheDoNotBecomeExtraWords
    @Test func blankBoundaryAndApostropheDoNotBecomeExtraWords() throws {
        let transcript = try Transcript.fromTokens(["▁", "l", "'", "acqua", "▁è", "▁fredda", "."],
                                                   timestamps: [0, 0.1, 0.15, 0.2, 0.5, 0.7, 1], durations: Array(repeating: 0.1, count: 7))
        #expect(transcript.words.map(\.text) == ["l'acqua", "è", "fredda."])
        #expect(transcript.words.allSatisfy { $0.endMs >= $0.startMs })
    }

    // ports: TranscriptTest#preservesSpeakerTurnOrderEvenWithOverlappingSpeakers
    @Test func preservesSpeakerTurnOrderEvenWithOverlappingSpeakers() throws {
        let transcript = Transcript([Word("a", 2000, 2500, "Yes."), Word("b", 1000, 2200, "Hello.")])
        let items = try JSON.parseObject(transcript.json()).array("items")
        #expect(items[0].object?["speaker"] == .string("a"))
        #expect(try items[1].object?.number("startMs") == 1000)
    }

    // ports: TranscriptTest#silenceExportsAnEmptyValidBody
    @Test func silenceExportsAnEmptyValidBody() throws {
        let json = try JSON.parseObject(try Transcript.fromTokens([], timestamps: [], durations: []).json())
        #expect(try json.number("wordCount") == 0)
        #expect(try json.array("items").isEmpty)
    }

    // ports: TranscriptTest#rejectsMissingAlignment
    @Test func rejectsMissingAlignment() {
        #expect(throws: ZirmetoError.self) { try Transcript.fromTokens(["▁hello"], timestamps: [], durations: []) }
    }

    // ports: TranscriptTest#rejectsNonfiniteAlignment
    @Test func rejectsNonfiniteAlignment() {
        #expect(throws: ZirmetoError.self) { try Transcript.fromTokens(["▁hello"], timestamps: [.nan], durations: [0.1]) }
    }

    // ports: TranscriptTest#rejectsBackwardTimes
    @Test func rejectsBackwardTimes() {
        #expect(throws: ZirmetoError.self) { try Transcript.fromTokens(["▁hello", "▁hello"], timestamps: [1, 0.5], durations: [0.1, 0.1]) }
    }

    // ports: TrackPlacementTest#everyUnicodeNumberIsSpeechForD16
    @Test func everyUnicodeNumberIsSpeechForD16() throws {
        // Every Unicode letter (L*, including supplementary plane 𐐀) and number (N*: Nd, Nl Ⅷ, No ² ½) extends
        // word endMs; trailing punctuation (.,!?) does not.
        for speech in ["²", "½", "Ⅷ", "\u{10400}"] {
            #expect(speech.unicodeScalars.contains(where: Transcript.isLetterOrDigit), "\(speech) must count as speech")
        }
        for mark in [".", ",", "!", "?"] {
            #expect(!mark.unicodeScalars.contains(where: Transcript.isLetterOrDigit), "\(mark) must not count as speech")
        }
        let words = try Transcript.timedWordsFromTokens(["▁x", "²", "."], timestamps: [1.0, 1.2, 1.5], durations: [0.2, 0.2, 0.1])
        #expect(words.map(\.word.text) == ["x²."])
        #expect(words.map(\.word.startMs) == [1000])
        #expect(words.map(\.word.endMs) == [1400])
        #expect(words.map(\.capMs) == [1600])
    }

    @Test func theBodyIsCompactJsonAndALanguageIsKeptWhenKnown() {
        let transcript = Transcript([Word("spk_1", 0, 20, "Hello")], language: "it")
        #expect(transcript.json() == #"{"format":"cassini.words.v1","language":"it","wordCount":1,"items":[{"speaker":"spk_1","startMs":0,"endMs":20,"text":"Hello"}]}"#)
        #expect(Transcript([]).json() == #"{"format":"cassini.words.v1","wordCount":0,"items":[]}"#)
    }

    @Test func sealedWordBytesKeepEscapesIntegerSpellingAndFieldOrder() {
        // The writer accepts Int64 even outside the reader's narrower interval.
        let body = Transcript([
            Word("\"/\\\r", .min, .max, "Hi\t\u{0} 🍎", lowConfidenceSpeaker: true),
            Word("b", 0, 1, "東京")
        ], language: "it\n").json()
        let expected = #"{"format":"cassini.words.v1","language":"it\n","wordCount":2,"items":["#
            + #"{"speaker":"\"/\\\r","startMs":-9223372036854775808,"endMs":9223372036854775807,"text":"Hi\t\u0000 🍎","lowConfidenceSpeaker":true},"#
            + #"{"speaker":"b","startMs":0,"endMs":1,"text":"東京"}]}"#
        #expect(body.utf8.elementsEqual(expected.utf8))
    }

    @Test func theSealDistinguishesCanonicallyEquivalentUTF8Spellings() {
        let composed = Transcript([Word("a", 0, 1, "\u{e9}")]).json()
        let decomposed = Transcript([Word("a", 0, 1, "e\u{301}")]).json()
        #expect(composed == decomposed)
        #expect(!composed.utf8.elementsEqual(decomposed.utf8))
    }
}

extension TranscriptTests {
    @Test func speakerConfidenceMetadataRoundTripsWithoutChangingLegacyWordBodies() throws {
        let ordinary = Word("ada", 0, 500, "Ready.")
        let uncertain = Word("ben", 300, 800, "Maybe.", lowConfidenceSpeaker: true)
        let source = Transcript([ordinary, uncertain])
        let items = try JSON.parseObject(source.json()).array("items")
        #expect(items[0].object?["lowConfidenceSpeaker"] == nil)
        #expect(items[1].object?["lowConfidenceSpeaker"] == .bool(true))
        #expect(try Transcript.fromJSON(source.json()) == source)
        let legacy = try Transcript.fromJSON(#"{"format":"cassini.words.v1","items":[{"speaker":"ada","startMs":0,"endMs":500,"text":"Ready."}]}"#)
        #expect(legacy.words == [ordinary])
        #expect(!legacy.words[0].lowConfidenceSpeaker)
        #expect(try SpeakerMerges.apply(source, aliases: ["ben": "ada"]).words[1].lowConfidenceSpeaker)
    }
}
