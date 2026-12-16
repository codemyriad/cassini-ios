import Foundation
import Testing
@testable import CassiniNotebook

@Suite struct RecurringTopicTitleTests {
    /// The cases of `cassini-summary-llm` d1528 and the cross-app title vectors (D-1531); nil keeps the dated default.
    @Test(arguments: [
        ("Solar Panels. solar panels. Battery pack. BATTERY PACK.", "Solar Panels · Battery pack"),
        ("wind farms. wind farms. solar farms. solar farms. solar farms. Grid costs. grid costs.", "solar farms · Grid costs"),
        ("Allora cioè, dell’Energia solare. Diciamo energia SOLARE! Sì, quindi, energia solare.", "Energia solare"),
        ("AI safety. ai safety. AI SAFETY.", "AI safety"),
        ("budget, review. budget, review. beta beta beta. co-op plan. CO-OP plan.", "co-op plan"),
        ("we're shipping, we're shipping. blue però bird. blue um bird.", nil),
        ("Okay yeah, actually basically. Okay yeah, actually basically. Allora quindi, allora quindi. Single topic.", nil),
        ("sprint 42 goals. sprint 42 goals.", nil),
        ("", nil)
    ] as [(String, String?)])
    func draftsTheRecurringTopics(text: String, expected: String?) {
        #expect(RecurringTopicTitle.draft(passages: [text]) == expected)
    }

    @Test func conversationalFillerNeverOutranksARareTopic() {
        let filler = Array(repeating: "Yeah I think you know we should, like, do something. Sì cioè secondo me va bene così.", count: 40)
        #expect(RecurringTopicTitle.draft(passages: filler + ["The hiring plan.", "Our hiring plan, then."]) == "hiring plan")
    }

    @Test func aPairNeverSpansTwoPassages() {
        #expect(RecurringTopicTitle.draft(passages: ["blue", "bird", "blue", "bird"]) == nil)
        #expect(RecurringTopicTitle.draft(passages: ["blue\nbird", "blue\nbird"]) == nil)
    }

    @Test func decomposedLettersCountAsTheirComposedForm() {
        #expect(RecurringTopicTitle.draft(passages: ["qualita\u{300} acqua", "qualità acqua"]) == "qualità acqua")
    }

    @Test func aMarkWithoutAComposedFormStaysInItsWord() {
        #expect(RecurringTopicTitle.draft(passages: ["q\u{307}bit design. Q\u{307}BIT DESIGN."]) == "q\u{307}bit design")
        #expect(RecurringTopicTitle.draft(passages: ["blue \u{307} bird. blue \u{307} bird."]) == nil, "a mark without a letter ends a phrase")
    }

    @Test func theSameWordsGiveTheSameDraft() {
        let passages = ["red fox. blue bird. green frog.", "green frog. blue bird. red fox."]
        for _ in 0..<20 { #expect(RecurringTopicTitle.draft(passages: passages) == "red fox · blue bird") }
    }

    @Test func onlyEnglishAndItalianFillerIsKnown() {
        for tag in ["en-US", "en", "EN_gb", "it-IT", "it"] { #expect(RecurringTopicTitle.supports(language: tag)) }
        for tag in ["fr-FR", "und", "", "ita-x", "es"] { #expect(!RecurringTopicTitle.supports(language: tag)) }
    }

    @Test func onlyAnEmptyOrUndPrimarySubtagIsUndetermined() {
        for tag in ["", " ", "und", "UND", "und-Latn", "und_IT"] { #expect(RecurringTopicTitle.isUndetermined(language: tag)) }
        for tag in ["en", "it-IT", "nl", "fr-FR", "undx"] { #expect(!RecurringTopicTitle.isUndetermined(language: tag)) }
    }

    @Test(arguments: [
        ("The of alpha beta gamma", true), // 2 of 5: exactly 40%.
        ("The of alpha beta gamma delta", false),
        ("Il di alfa beta gamma", true),
        ("Il di alfa beta gamma delta", false),
        ("the 1 2 3, 4!", true), // Numbers and punctuation are not words.
        ("ai alpha", true), ("AI alpha", false), // The acronym is no evidence.
        ("the dell’energia l’acqua", false), // An elided word counts once, whole.
        ("", false), ("42 ...", false)
    ] as [(String, Bool)])
    func knownFillerIsAtLeastFortyPercentOfTheWords(text: String, expected: Bool) {
        #expect(RecurringTopicTitle.hasKnownFiller(passages: [text]) == expected)
    }

    /// Bug class 1: twice the words take about twice the time, up to an 11-hour transcript.
    @Test func elevenHoursAreLinear() throws {
        func passages(_ words: Int) -> [String] {
            func name(_ value: Int) -> String { // Letters only, so every word counts.
                String(String.UnicodeScalarView([value / 676 % 26, value / 26 % 26, value % 26, value % 7].map { Unicode.Scalar(UInt8(97 + $0)) }))
            }
            return stride(from: 0, to: words, by: 10).map { from in
                (from..<from + 10).map { name($0 &* 7919 % 17_576) }.joined(separator: " ")
            }
        }
        let half = passages(50_000), full = passages(100_000)
        _ = RecurringTopicTitle.draft(passages: half)
        let short = try measureThreadCPU { RecurringTopicTitle.draft(passages: half) }.elapsed
        let long = try measureThreadCPU { RecurringTopicTitle.draft(passages: full) }.elapsed
        #expect(long < short * 5, "\(short) for 50k words, \(long) for 100k")
    }
}
