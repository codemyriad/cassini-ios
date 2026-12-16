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

    /// Whether enough of the words are English or Italian filler to take them for those languages. Every word counts,
    /// before elisions and short words are dealt with; the acronym "AI" is no evidence of Italian.
    public static func hasKnownFiller(passages: some Sequence<String>) -> Bool {
        var total = 0, hits = 0
        for passage in passages {
            forEachToken(passage) { token in
                guard let word = token else { return }
                total += 1
                if word != "AI", filler.contains(word.lowercased()) { hits += 1 }
            }
        }
        return total > 0 && 100 * hits >= minimumFillerPercent * total
    }

    /// The draft for `passages`, the spoken text alone: no speaker labels and no times. A pair never spans two passages.
    public static func draft(passages: some Sequence<String>) -> String? {
        let found = topics(in: passages)
        return found.isEmpty ? nil : found.joined(separator: separator)
    }

    private struct Pair {
        let surface: String
        let first: String
        let second: String
        let order: Int
        var count = 1
    }

    /// The most frequent pair said at least twice, and the next one that shares no word with it; the first said wins
    /// a tie. Each keeps its first spelling.
    static func topics(in passages: some Sequence<String>) -> [String] {
        var pairs: [String: Pair] = [:]
        for passage in passages {
            var previous: (text: String, key: String)?
            forEachToken(passage) { token in
                guard var word = token else { previous = nil; return }
                if let rest = withoutElision(word) { previous = nil; word = rest }
                let key = word.lowercased()
                guard isContent(word, key: key) else { previous = nil; return }
                if let previous, previous.key != key {
                    let pairKey = previous.key + " " + key
                    if pairs[pairKey] != nil {
                        pairs[pairKey]?.count += 1
                    } else {
                        pairs[pairKey] = Pair(surface: previous.text + " " + word, first: previous.key, second: key,
                                              order: pairs.count)
                    }
                }
                previous = (word, key)
            }
        }
        guard let best = mostFrequent(pairs.values) else { return [] }
        let used: Set<String> = [best.first, best.second]
        let other = mostFrequent(pairs.values.lazy.filter { !used.contains($0.first) && !used.contains($0.second) })
        return [best.surface] + (other.map { [$0.surface] } ?? [])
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

    /// Calls `body` with each word (letters with their combining marks, joined by inner hyphens and apostrophes), and
    /// with nil for anything else that is not a space: punctuation, digits, a mark without a letter and line breaks end
    /// a phrase.
    private static func forEachToken(_ text: String, _ body: (String?) -> Void) {
        let scalars = text.precomposedStringWithCanonicalMapping.unicodeScalars
        var index = scalars.startIndex
        while index < scalars.endIndex {
            guard isLetter(scalars[index]) else {
                let scalar = scalars[index]
                if !scalar.properties.isWhitespace || scalar == "\n" || scalar == "\r" { body(nil) }
                index = scalars.index(after: index)
                continue
            }
            let start = index
            while index < scalars.endIndex {
                if isLetter(scalars[index]) || isMark(scalars[index]) { index = scalars.index(after: index); continue }
                let next = scalars.index(after: index)
                guard isJoiner(scalars[index]), next < scalars.endIndex, isLetter(scalars[next]) else { break }
                index = next
            }
            body(String(scalars[start..<index]))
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
    private static let filler: Set<String> = Set((english + " " + italian).split(whereSeparator: \.isWhitespace).map(String.init))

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
