import Foundation

/// The zero-download draft title of a finished transcript (D-1488, `cassini-summary-llm` experiments d1527 and d1528):
/// up to two pairs of adjacent words that came back, "Solar panels · Battery pack". It needs no model, no summary, no
/// other notes and no network. Nil when nothing recurs: the note then keeps its dated default title ("Voice note 8
/// Oct, 09:41"), which is iOS's fallback without history.
///
/// Only English and Italian filler is known here, so callers ask `supports(language:)` first, and `hasKnownFiller` when
/// nobody said the language (the gate of cassini-ux `contract/TITLES.md`). One pass over the words for each question, so an 11-hour transcript costs no more per word than a short one.
public enum RecurringTopicTitle {
    static let separator = " · "
    static let minimumCount = 2
    static let minimumFillerPercent = 40
    public static let evidenceMaxCodePoints = 1200
    static let twoTopicWindowCodePoints = 599

    /// Single-source Stage 1 recurring-topic analysis used for both instant drafts and Stage 2 standalone refinement.
    public struct Analysis: Equatable, Sendable {
        /// The Stage 1 recurring-topic draft string (`"Topic A"` or `"Topic A · Topic B"`).
        public let draft: String
        /// Bounded evidence (at most 1,200 Unicode code points) built from the NFC prefix-stripped spoken text.
        public let evidence: String

        public init(draft: String, evidence: String) {
            self.draft = draft
            self.evidence = evidence
        }
    }

    /// Whether the filler of `tag`'s language is known. `tag` is BCP-47.
    public static func supports(language tag: String) -> Bool {
        let code = primarySubtag(tag)
        return code == "en" || code == "it"
    }

    /// Whether `tag` names no language: empty, or `und` with or without further subtags.
    public static func isUndetermined(language tag: String) -> Bool {
        let code = primarySubtag(tag)
        return code.isEmpty || code == TranscriptLanguage.undetermined
    }

    private static func primarySubtag(_ tag: String) -> String {
        tag.trimmingCharacters(in: .whitespacesAndNewlines).prefix { $0 != "-" && $0 != "_" }.lowercased()
    }

    /// NFC prefix-stripped spoken text joined with LF (`\n`).
    static func spokenText(passages: some Sequence<String>) -> String {
        spokenLines(from: passages).joined(separator: "\n")
    }

    /// Whether enough of the words are English or Italian filler to take them for those languages. Every word counts,
    /// after prefix removal and before elisions and length filtering; the acronym "AI" is no evidence of Italian.
    public static func hasKnownFiller(passages: some Sequence<String>) -> Bool {
        var total = 0, hits = 0
        for line in spokenLines(from: passages) {
            forEachToken(inNormalized: line) { token, _ in
                guard let word = token else { return }
                total += 1
                if word != "AI", filler.contains(word.lowercased()) { hits += 1 }
            }
        }
        return total > 0 && 100 * hits >= minimumFillerPercent * total
    }

    /// The draft for `passages`, the spoken text alone: no speaker labels and no times. A pair never spans two passages.
    public static func draft(passages: some Sequence<String>) -> String? {
        let text = spokenText(passages: passages)
        guard !text.isEmpty else { return nil }
        let found = winningTopics(inNormalizedText: text)
        return found.isEmpty ? nil : found.map(\.surface).joined(separator: separator)
    }

    /// Stage 1 analysis for `passages`: recurring-topic draft and bounded standalone evidence (<= 1,200 Unicode
    /// code points). Returns `nil` when no recurring topic pair qualifies.
    public static func analyze(passages: some Sequence<String>) -> Analysis? {
        let text = spokenText(passages: passages)
        guard !text.isEmpty else { return nil }
        let found = winningTopics(inNormalizedText: text)
        guard !found.isEmpty else { return nil }
        let draft = found.map(\.surface).joined(separator: separator)
        let evidence = buildEvidence(from: text, topics: found)
        return Analysis(draft: draft, evidence: evidence)
    }

    /// Counts words using the Stage 1 tokenizer on NFC-normalized text.
    public static func wordCount(in text: String) -> Int {
        var count = 0
        forEachToken(text) { token, _ in
            if token != nil { count += 1 }
        }
        return count
    }

    /// NFC lowercase keys of every non-stop word in `text`, using Stage 1 tokenization,
    /// Italian elision rules, and stop lists (literal `"AI"` counts as content).
    public static func nonStopKeys(in text: String) -> [String] {
        var keys: [String] = []
        forEachToken(text) { token, _ in
            guard var word = token else { return }
            if let rest = withoutElision(word) { word = rest }
            let key = word.lowercased()
            if word == "AI" || !filler.contains(key) {
                keys.append(key)
            }
        }
        return keys
    }

    /// NFC lowercase keys of all Stage 1 tokens in `text` (including elision remainders).
    public static func tokenKeys(in text: String) -> Set<String> {
        var keys: Set<String> = []
        forEachToken(text) { token, _ in
            guard let word = token else { return }
            keys.insert(word.lowercased())
            if let rest = withoutElision(word) {
                keys.insert(rest.lowercased())
            }
        }
        return keys
    }

    /// Infers `"en"` or `"it"` when `text` has strictly more exclusive filler tokens from one of those languages.
    /// Returns `nil` when neither language has more exclusive filler tokens (including ties or zero hits).
    public static func inferredFillerLanguage(in text: String) -> String? {
        var en = 0, it = 0
        forEachToken(text) { token, _ in
            guard let word = token, word != "AI" else { return }
            let key = word.lowercased()
            if let mark = word.unicodeScalars.firstIndex(where: isApostrophe),
               elisions.contains(word[..<mark].lowercased()) {
                it += 1
                return
            }
            if englishOnlyFiller.contains(key) { en += 1 }
            else if italianOnlyFiller.contains(key) { it += 1 }
        }
        if en > it { return "en" }
        if it > en { return "it" }
        return nil
    }

    /// Returns true when `text` contains a stop word belonging exclusively to a language other than `targetLanguage`
    /// (or to either `en`/`it` exclusively when `targetLanguage` is `nil`, for ambiguous `und` evidence)
    /// that is not present as filler in `evidence`.
    public static func hasOppositeLanguageStopWord(in text: String, targetLanguage: String?, evidence: String) -> Bool {
        let code = targetLanguage.map(primarySubtag)
        let forbidden: Set<String>
        let forbidItalianElision: Bool
        switch code {
        case "en":
            forbidden = italianOnlyFiller
            forbidItalianElision = true
        case "it":
            forbidden = englishOnlyFiller
            forbidItalianElision = false
        case nil:
            forbidden = englishOnlyFiller.union(italianOnlyFiller)
            forbidItalianElision = true
        default:
            return false
        }
        let evidenceKeys = fillerTokenKeys(in: evidence)
        var mismatch = false
        forEachToken(text) { token, _ in
            guard !mismatch, let word = token else { return }
            let key = word.lowercased()
            if forbidItalianElision, let mark = word.unicodeScalars.firstIndex(where: isApostrophe),
               elisions.contains(word[..<mark].lowercased()), !evidenceKeys.contains(key) {
                mismatch = true
                return
            }
            if word != "AI", forbidden.contains(key), !evidenceKeys.contains(key) {
                mismatch = true
            }
        }
        return mismatch
    }

    private static func fillerTokenKeys(in text: String) -> Set<String> {
        var keys: Set<String> = []
        forEachToken(text) { token, _ in
            guard let word = token, word != "AI" else { return }
            keys.insert(word.lowercased())
            if let rest = withoutElision(word) {
                keys.insert(rest.lowercased())
            }
        }
        return keys
    }

    private struct Pair {
        let surface: String
        let first: String
        let second: String
        let order: Int
        let firstOffset: Int
        var count = 1
    }

    /// The most frequent pair said at least twice, and the next one that shares no word with it; the first said wins
    /// a tie. Each keeps its first spelling.
    static func topics(in passages: some Sequence<String>) -> [String] {
        let text = spokenText(passages: passages)
        guard !text.isEmpty else { return [] }
        return winningTopics(inNormalizedText: text).map(\.surface)
    }

    private static func winningTopics(inNormalizedText text: String) -> [Pair] {
        var pairs: [String: Pair] = [:]
        var previous: (text: String, key: String, startOffset: Int)?
        forEachToken(inNormalized: text) { token, startOffset in
            guard var word = token else { previous = nil; return }
            var wordStart = startOffset
            if let rest = withoutElision(word) {
                previous = nil
                wordStart += word.unicodeScalars.count - rest.unicodeScalars.count
                word = rest
            }
            let key = word.lowercased()
            guard isContent(word, key: key) else { previous = nil; return }
            if let previous, previous.key != key {
                let pairKey = previous.key + " " + key
                if pairs[pairKey] != nil {
                    pairs[pairKey]?.count += 1
                } else {
                    pairs[pairKey] = Pair(surface: previous.text + " " + word, first: previous.key, second: key,
                                          order: pairs.count, firstOffset: previous.startOffset)
                }
            }
            previous = (word, key, wordStart)
        }
        guard let best = mostFrequent(pairs.values) else { return [] }
        let used: Set<String> = [best.first, best.second]
        let other = mostFrequent(pairs.values.lazy.filter { !used.contains($0.first) && !used.contains($0.second) })
        return other.map { [best, $0] } ?? [best]
    }

    private static func buildEvidence(from text: String, topics: [Pair]) -> String {
        let scalars = text.unicodeScalars
        let total = scalars.count
        guard total > evidenceMaxCodePoints else { return text }
        let windowLength = topics.count == 1 ? evidenceMaxCodePoints : twoTopicWindowCodePoints
        let half = windowLength / 2
        let maxStart = total - windowLength
        let windows = topics.prefix(2).map { topic -> String in
            let startOffset = min(max(0, topic.firstOffset - half), maxStart)
            let startIndex = scalars.index(scalars.startIndex, offsetBy: startOffset)
            let endIndex = scalars.index(startIndex, offsetBy: windowLength)
            return String(scalars[startIndex..<endIndex])
        }
        return windows.joined(separator: "\n")
    }

    /// Exact match for the shared `vectors/titles/verify.py` `PREFIX` oracle.
    private static let prefixRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"^(?:\[[^\]\n]*\]\s*)*(?:\d{1,2}:\d\d(?::\d\d)?\s+)?(?:[^:\n]{1,80}:\s+)?"#)
    }()

    private static func spokenLines(from passages: some Sequence<String>) -> [String] {
        var lines: [String] = []
        for passage in passages {
            let nfc = passage.precomposedStringWithCanonicalMapping
            for rawLine in splitLines(nfc) {
                lines.append(stripLinePrefix(rawLine))
            }
        }
        return lines
    }

    private static func isLineBreak(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x000A, 0x000B, 0x000C, 0x000D, 0x001C, 0x001D, 0x001E, 0x0085, 0x2028, 0x2029: true
        default: false
        }
    }

    /// Splits `text` on Unicode line boundaries like Python's `str.splitlines()`, preserving interior blank lines.
    private static func splitLines(_ text: String) -> [Substring] {
        let scalars = text.unicodeScalars
        var lines: [Substring] = []
        var lineStart = scalars.startIndex
        var cursor = lineStart
        while cursor < scalars.endIndex {
            let scalar = scalars[cursor]
            if isLineBreak(scalar) {
                lines.append(Substring(scalars[lineStart..<cursor]))
                cursor = scalars.index(after: cursor)
                if scalar == "\r", cursor < scalars.endIndex, scalars[cursor] == "\n" {
                    cursor = scalars.index(after: cursor)
                }
                lineStart = cursor
            } else {
                cursor = scalars.index(after: cursor)
            }
        }
        if lineStart < scalars.endIndex {
            lines.append(Substring(scalars[lineStart..<scalars.endIndex]))
        }
        return lines
    }

    /// Trims a single NFC line and strips leading bracket tags, optional clock, and optional speaker label per `PREFIX`.
    private static func stripLinePrefix(_ nfcLine: Substring) -> String {
        let scalars = nfcLine.unicodeScalars
        var start = scalars.startIndex
        var end = scalars.endIndex
        while start < end, scalars[start].properties.isWhitespace {
            start = scalars.index(after: start)
        }
        while end > start {
            let before = scalars.index(before: end)
            guard scalars[before].properties.isWhitespace else { break }
            end = before
        }
        guard start < end else { return "" }
        let trimmed = String(scalars[start..<end])
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        if let match = prefixRegex.firstMatch(in: trimmed, options: .anchored, range: range),
           match.range.length > 0,
           let swiftRange = Range(match.range, in: trimmed)
        {
            return String(trimmed[swiftRange.upperBound...])
        }
        return trimmed
    }

    private static func mostFrequent(_ pairs: some Sequence<Pair>) -> Pair? {
        var best: Pair?
        for pair in pairs where pair.count >= minimumCount {
            if let current = best, current.count > pair.count
                || (current.count == pair.count && current.order < pair.order) { continue }
            best = pair
        }
        return best
    }

    /// Calls `body` with each word (letters with their combining marks, joined by inner hyphens and apostrophes) and
    /// its Unicode scalar start offset, and with nil for anything else that is not a space: punctuation, digits, a mark
    /// without a letter and line breaks end a phrase.
    private static func forEachToken(_ text: String, _ body: (String?, Int) -> Void) {
        forEachToken(inNormalized: text.precomposedStringWithCanonicalMapping, body)
    }

    private static func forEachToken(inNormalized text: String, _ body: (String?, Int) -> Void) {
        let scalars = text.unicodeScalars
        var index = scalars.startIndex
        var offset = 0
        while index < scalars.endIndex {
            guard isLetter(scalars[index]) else {
                let scalar = scalars[index]
                if !scalar.properties.isWhitespace || isLineBreak(scalar) { body(nil, offset) }
                index = scalars.index(after: index)
                offset += 1
                continue
            }
            let start = index
            let startOffset = offset
            while index < scalars.endIndex {
                if isLetter(scalars[index]) || isMark(scalars[index]) {
                    index = scalars.index(after: index)
                    offset += 1
                    continue
                }
                let next = scalars.index(after: index)
                guard isJoiner(scalars[index]), next < scalars.endIndex, isLetter(scalars[next]) else { break }
                index = next
                offset += 1
            }
            body(String(scalars[start..<index]), startOffset)
        }
    }

    private static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: true
        default: false
        }
    }

    /// A mark that NFC leaves apart from its letter ("q̇"), and the vowel signs of Indic scripts.
    private static func isMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: true
        default: false
        }
    }

    private static func isJoiner(_ scalar: Unicode.Scalar) -> Bool { scalar == "-" || isApostrophe(scalar) }
    private static func isApostrophe(_ scalar: Unicode.Scalar) -> Bool { scalar == "'" || scalar == "\u{2019}" }

    /// The noun of an Italian elision ("dell’energia" → "energia"), which starts a new phrase; nil for another word.
    private static func withoutElision(_ word: String) -> String? {
        guard let mark = word.unicodeScalars.firstIndex(where: isApostrophe),
              elisions.contains(word[..<mark].lowercased()) else { return nil }
        return String(word.unicodeScalars[word.unicodeScalars.index(after: mark)...])
    }

    private static func isContent(_ word: String, key: String) -> Bool {
        let length = word.unicodeScalars.count
        guard length <= 40, !word.unicodeScalars.contains(where: isApostrophe) else { return false }
        // The Italian preposition "ai" is filler; the acronym is a topic.
        guard word == "AI" || !filler.contains(key) else { return false }
        // Two letters are a word of a topic only as an acronym: "UX", "QA".
        return length >= 3 || (word == word.uppercased() && word != key)
    }

    private static let elisions: Set<String> = ["l", "d", "all", "dall", "dell", "nell", "sull", "c", "un", "quest", "quell",
                                                "anch", "cos", "com"]

    /// Function words, conversational filler and generic meeting words of both languages; people switch between them
    /// within a sentence, so each list applies to both. The lists of d1528 at `1513e09`.
    private static let englishFiller: Set<String> = Set(english.split(whereSeparator: \.isWhitespace).map(String.init))
    private static let italianFiller: Set<String> = Set(italian.split(whereSeparator: \.isWhitespace).map(String.init))
    private static let englishOnlyFiller: Set<String> = englishFiller.subtracting(italianFiller)
    private static let italianOnlyFiller: Set<String> = italianFiller.subtracting(englishFiller)
    private static let filler: Set<String> = englishFiller.union(italianFiller)

    private static let english = """
        a about above across actually after again against agree agreed ah ain all already alright also although
        always am an and another any anybody anyone anything approve approved are aren around as at away back
        basically be because been before being believe below between beyond both but by bye call can cancel
        canceled cancelled cannot chose come coming committed confirm confirmed cool could couldn decide decided
        definitely did didn discuss discussed do does doesn doing don done down during each either else er even
        ever every everybody everyone everything exactly feel few fine for from further get gets getting give go
        goes going gone gonna good got great guess had hadn has hasn have haven having he hello her here hers
        herself hey hi him himself his hmm how i if in into is isn it its itself just kind know knows let lets
        like look looking made make makes making many may maybe me mean means meeting mhm might mine more most
        much must my myself near need neither never nice no nobody nor not nothing now obviously of off oh ok
        okay on once one only or other ought our ours ourselves out over own perhaps please pretty probably put
        quite rather really reject rejected remember right said same saw say saying says see shall she should
        shouldn signed simply since so some somebody someone something sometimes sorry sort still such suppose
        sure sync take taking talk talking tell than thank thanks that the their theirs them themselves then
        there these they thing things think thinking this those though thought through to today told too try
        trying two uh uhm um umm under understand unless until up us use using very voted wanna want was wasn
        way we well went were weren what when where whether which while who whom whose why will with without won
        would wouldn yeah yep yes yet you your yours yourself yourselves yup
        """

    private static let italian = """
        abbiamo adesso agli ai al alla alle allo allora altra altre altri altro anche ancora andare andiamo
        annullato approvata approvato approviamo avere avete aveva beh bene bisogna boh capire capito certo che
        chi chiamata ci ciao cioè coi col come comunque con confermata confermato cosa cosi così credo cui da
        dagli dai dal dall dalla dalle dallo decidiamo decisa deciso degli dei del dell della delle dello detto
        deve devo di dice dici diciamo dico dire dobbiamo dopo dove dunque e ecco ed eh era erano ero esatto
        essere fa facciamo faccio fai fanno fare fatto fra gia giusto già gli grazie ha hai hanno ho il in
        infatti insomma invece io la le lei lo loro lui là lì ma magari mai me meno mentre mh mi mia mie miei
        mio molta molte molti molto ne negli nei nel nell nella nelle nello nessuno niente noi non nostra nostre
        nostri nostro nulla o od oggi ogni oppure parlare parliamo penso per perche perchè perché però piu più
        poca poche pochi poco poi possiamo posso possono potete praticamente prima proprio puoi pure può qua
        qualche qualcosa qualcuno quale quali quando quanta quante quanti quanto quegli quei quel quella quelle
        quelli quello questa queste questi questo qui quindi rifiutato riunione sa sai sappiamo sarebbe sarà
        scelta scelto se sei sembra sempre senza serve si sia siamo siano siete so solo sono sta stai stanno
        stata state stati stato stessa stesse stessi stesso stiamo sto su sua sue sugli sui sul sull sulla sulle
        sullo suo suoi sì tanta tante tanti tanto te ti tipo tra tu tua tue tuo tuoi tutta tutte tutti tutto un
        una uno va vabbene vabbè vabbé vado vai vedere vediamo veramente vi visto vogliamo voglio voi vostra
        vostre vostri vostro vuole è
        """
}
