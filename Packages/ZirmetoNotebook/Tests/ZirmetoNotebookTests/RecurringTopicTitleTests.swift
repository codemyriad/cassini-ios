import Foundation
import Testing
@testable import ZirmetoNotebook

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

    @Test func analysisStripsPrefixesNormalizesNFCAndKeepsWholeTextThrough1200CodePoints() throws {
        let passages = [
            "[00:01] Elena: Piano per la qualita\u{300} acqua.",
            "00:05 Marco: Rivediamo la qualità acqua domani."
        ]
        let analysis = try #require(RecurringTopicTitle.analyze(passages: passages))
        let spoken = RecurringTopicTitle.spokenText(passages: passages)
        #expect(analysis.draft == "qualità acqua")
        #expect(spoken == "Piano per la qualità acqua.\nRivediamo la qualità acqua domani.")
        #expect(analysis.evidence == spoken)
    }

    @Test func prefixStrippingMatchesOracleForEmojiNumericDate80ScalarLimitAndUnicodeBreaks() throws {
        // Repeated emoji-labeled speaker must neither become a topic nor leak to evidence.
        let emojiPassages = ["🎙 Alice Smith: blue", "🎙 Alice Smith: green"]
        #expect(RecurringTopicTitle.draft(passages: emojiPassages) == nil)
        #expect(RecurringTopicTitle.spokenText(passages: emojiPassages) == "blue\ngreen")

        // Numeric, Date:, and emoji labels follow the oracle with no invented exception list.
        let oraclePassages = [
            "[00:01] 123: Harbor rollout plan.",
            "Date: Harbor rollout review.",
            "🎙 Speaker 2: Harbor rollout notes."
        ]
        let oracleAnalysis = try #require(RecurringTopicTitle.analyze(passages: oraclePassages))
        #expect(oracleAnalysis.draft == "Harbor rollout")
        #expect(oracleAnalysis.evidence == "Harbor rollout plan.\nHarbor rollout review.\nHarbor rollout notes.")

        // 80-scalar limit counts Unicode scalars (including emoji surrogate pairs); 81 scalars stay intact.
        let label80 = String(repeating: "🎙", count: 80)
        let label81 = String(repeating: "🎙", count: 81)
        #expect(RecurringTopicTitle.spokenText(passages: ["\(label80): alpha"]) == "alpha")
        #expect(RecurringTopicTitle.spokenText(passages: ["\(label81): alpha"]) == "\(label81): alpha")

        // Unicode line breaks and interior blank lines follow Python splitlines().
        let multiline = "Alice: first line\u{2028}Bob: second line\r\n\r\nCarol: third line\n"
        #expect(RecurringTopicTitle.spokenText(passages: [multiline]) == "first line\nsecond line\n\nthird line")
    }

    @Test func oneTopicEvidenceUsesCentered1200CodePointWindowClampedToBounds() throws {
        let pad = String(repeating: "a", count: 1400)
        let middlePassages = ["\(pad) Harbor rollout plan \(pad) Harbor rollout review."]
        let middle = try #require(RecurringTopicTitle.analyze(passages: middlePassages))
        let spoken = RecurringTopicTitle.spokenText(passages: middlePassages)
        #expect(middle.draft == "Harbor rollout")
        #expect(middle.evidence.unicodeScalars.count == 1200)
        let matchRange = try #require(spoken.range(of: "Harbor rollout"))
        let p = spoken.unicodeScalars.distance(from: spoken.unicodeScalars.startIndex, to: matchRange.lowerBound)
        let total = spoken.unicodeScalars.count
        let expectedStart = min(max(0, p - 600), total - 1200)
        let scalars = Array(spoken.unicodeScalars)
        #expect(middle.evidence == String(String.UnicodeScalarView(scalars[expectedStart..<(expectedStart + 1200)])))
        #expect(middle.evidence.contains("Harbor rollout"))

        // Near start -> clamped to 0.
        let nearStart = try #require(RecurringTopicTitle.analyze(passages: [
            "Harbor rollout \(pad) \(pad) Harbor rollout"
        ]))
        #expect(nearStart.evidence.unicodeScalars.count == 1200)
        #expect(nearStart.evidence.hasPrefix("Harbor rollout"))

        // Near end -> clamped to total - 1200.
        let nearEnd = try #require(RecurringTopicTitle.analyze(passages: [
            "\(pad) \(pad) Harbor rollout. Harbor rollout."
        ]))
        #expect(nearEnd.evidence.unicodeScalars.count == 1200)
        #expect(nearEnd.evidence.hasSuffix("Harbor rollout. Harbor rollout."))
    }

    @Test func twoTopicEvidenceUses599CodePointWindowsJoinedWithLFInDraftOrder() throws {
        let pad = String(repeating: "b", count: 900)
        // "battery pack" appears earlier (2x); "solar panels" appears later (3x) so draft order is solar panels · battery pack.
        let analysis = try #require(RecurringTopicTitle.analyze(passages: [
            "Intro \(String(repeating: "x", count: 40)) battery pack \(pad) battery pack \(pad) solar panels \(pad) solar panels. solar panels."
        ]))
        #expect(analysis.draft == "solar panels · battery pack")
        #expect(analysis.evidence.unicodeScalars.count == 1199)
        let parts = analysis.evidence.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(parts.count == 2)
        #expect(parts[0].unicodeScalars.count == 599)
        #expect(parts[1].unicodeScalars.count == 599)
        #expect(parts[0].contains("solar panels"))
        #expect(parts[1].contains("battery pack"))
    }

    @Test func evidenceCountsUnicodeCodePointsNotGraphemeClusters() throws {
        // "q\u{307}" stays 2 Unicode code points in NFC.
        let repeated = String(repeating: "q\u{307}", count: 700) // 1,400 code points, 700 grapheme clusters
        let passages = ["Harbor rollout \(repeated) Harbor rollout"]
        let analysis = try #require(RecurringTopicTitle.analyze(passages: passages))
        #expect(RecurringTopicTitle.spokenText(passages: passages).unicodeScalars.count > 1200)
        #expect(analysis.evidence.unicodeScalars.count == 1200)
    }

    @Test func stageOneNonStopKeysPreserveLiteralAIAndResolveElisions() {
        #expect(RecurringTopicTitle.wordCount(in: "Piano dell’energia solare per AI") == 5)
        #expect(RecurringTopicTitle.nonStopKeys(in: "Piano dell’energia solare per AI e ai clienti") == [
            "piano", "energia", "solare", "ai", "clienti"
        ])
        #expect(RecurringTopicTitle.inferredFillerLanguage(in: "the Atlas Rollout and the Atlas Rollout") == "en")
        #expect(RecurringTopicTitle.inferredFillerLanguage(in: "in Atlas Rollout in Atlas Rollout") == nil)
        #expect(RecurringTopicTitle.hasOppositeLanguageStopWord(
            in: "Il Atlas Rollout",
            targetLanguage: nil,
            evidence: "in Atlas Rollout in Atlas Rollout"
        ))
    }
}
