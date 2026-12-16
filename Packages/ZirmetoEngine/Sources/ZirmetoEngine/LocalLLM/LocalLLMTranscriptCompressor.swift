import Foundation

/// Deterministic decision-preserving transcript compressor ported from `bin/transcript_compress.py`
/// in `codemyriad/cassini-summary-llm`.
///
/// Protects turns containing decisions, reversals/cancellations, commitments, questions, dates,
/// multi-line/unlabeled blocks, and direct replies to protected/preferred cues. Throws
/// `LocalLLMHarnessError.protectedContentExceedsBudget` rather than silently dropping protected
/// content or overflowing unsupported languages.
public enum LocalLLMTranscriptCompressor {
    public static let supportedLanguages: Set<String> = ["en", "it"]

    private struct Turn {
        let index: Int
        let prefix: String
        let speaker: String
        var body: String
        var protected: Bool
        var preferred: Bool
        var replyToPrevious: Bool

        func render() -> String {
            prefix + body
        }
    }

    // Precompiled regexes (never compiled inside loops).
    private static let labelRegex = try! NSRegularExpression(
        pattern: #"^(?:\[(?:\d+:)?\d{1,2}:\d{2}\]\s*)?([\p{L}\p{N}_'’-]{1,40}(?: [A-ZÀ-Þ0-9][\p{L}\p{N}_'’-]{0,39}){0,2}):[ \t]+"#
    )
    private static let stutterRegex = try! NSRegularExpression(
        pattern: #"\b(i think|we should|i mean|we need to|i|we|the|um|uh)(?:,?[ \t]+\1\b)+"#,
        options: [.caseInsensitive]
    )
    private static let inlineFillerRegex = try! NSRegularExpression(
        pattern: #"\b(?:um+|uh+(?![- ]huh\b)|erm)\b,?[ \t]*"#,
        options: [.caseInsensitive]
    )
    private static let parentheticalRegex = try! NSRegularExpression(
        pattern: #",[ \t]*you know,[ \t]*"#,
        options: [.caseInsensitive]
    )
    private static let questionRegex = try! NSRegularExpression(
        pattern: #"^(?:do|does|did|can|could|would|should|will|are|is|have|has|who|what|when|where|why|how)\b"#,
        options: [.caseInsensitive]
    )
    private static let strongRegex = try! NSRegularExpression(
        pattern: #"[?？]|\b(?:decid\w*|decision\w*|agreed?|approv\w*|reject\w*|commit\w*|cancel\w*|abort\w*|revert\w*|rollback|roll back|revers\w*|postpon\w*|delay\w*|defer\w*|scrapp\w*|call(?:ed)? off|hold off|is off|action|owner|deadline|due|assign\w*|today|tomorrow|yesterday|next week|monday|tuesday|wednesday|thursday|friday|saturday|sunday|january|february|april|june|july|august|september|october|november|december|(?:may|march) \d{1,2}|\d{1,2} (?:may|march)|\d{1,4}[-/]\d{1,2}|deciso|decisione|concordato|approvato|annull\w*|rimand\w*|sospes\w*|scadenza|responsabile|entro|domani|lunedì|martedì|mercoledì|giovedì|venerdì|sabato|domenica)\b"#,
        options: [.caseInsensitive]
    )
    private static let weakRegex = try! NSRegularExpression(
        pattern: #"\d|\b(?:will|shall|must|may|please|promise\w*|need to|going to|let['’]s)\b|['’]ll\b"#,
        options: [.caseInsensitive]
    )

    private static let fillers: Set<String> = [
        "um", "uh", "erm", "hmm", "uh huh", "mm hmm", "mhm",
    ]
    private static let smallTalk: Set<String> = [
        "hello", "hi", "hi everyone", "hello everyone", "good morning",
        "good afternoon", "thanks everyone", "see you", "bye", "goodbye",
    ]
    private static let edgeChat: Set<String> = fillers.union(smallTalk)
    private static let replies: Set<String> = [
        "yes", "no", "yep", "nope", "yeah", "sure", "okay", "ok", "right",
        "absolutely", "agreed", "correct", "uh huh", "mm hmm", "mhm", "sì", "certo",
    ]

    /// Compresses `text` to fit within `tokenBudget` while protecting decisions, cancellations,
    /// commitments, questions, dates, and their replies.
    ///
    /// Throws `LocalLLMHarnessError.protectedContentExceedsBudget` if protected content alone
    /// exceeds `tokenBudget`, or if `language` is not covered by the decision-protection rules.
    public static func compressPreservingDecisions(
        _ text: String,
        tokenBudget: Int,
        countTokens: (String) -> Int = LocalLLMSummaryPrompt.estimateTokens,
        language: String = "en"
    ) throws -> String {
        let estimated = countTokens(text)
        if estimated <= tokenBudget {
            return text
        }
        guard tokenBudget >= 1, supportedLanguages.contains(language) else {
            throw LocalLLMHarnessError.protectedContentExceedsBudget(
                estimatedTokens: estimated,
                tokenBudget: tokenBudget
            )
        }
        let out = try compressTranscript(
            text,
            trimSmallTalk: true,
            tokenBudget: tokenBudget,
            tokenCounter: countTokens
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        if out.isEmpty {
            // Only happens for a single oversized non-protected turn; safe to bound.
            return LocalLLMSummaryPrompt.trimToTokenBudget(text, maxTokens: tokenBudget, countTokens: countTokens)
        }
        return out
    }

    /// Compresses `text` using decision-preserving turn cleaning, TF-IDF salience selection,
    /// and micro-turn merging. Throws `LocalLLMHarnessError.protectedContentExceedsBudget`
    /// if protected content cannot fit in `tokenBudget`.
    public static func compressTranscript(
        _ text: String,
        trimSmallTalk: Bool = true,
        tokenBudget: Int? = nil,
        tokenCounter: (String) -> Int = LocalLLMSummaryPrompt.estimateTokens
    ) throws -> String {
        if let budget = tokenBudget, budget < 1 {
            throw LocalLLMHarnessError.protectedContentExceedsBudget(
                estimatedTokens: tokenCounter(text),
                tokenBudget: budget
            )
        }
        let turns = cleanTurns(parseTurns(text), trimSmallTalk: trimSmallTalk)
        var result = mergeMicroTurns(turns)
        if let budget = tokenBudget, tokenCounter(result) > budget {
            let salient = selectSalient(turns, tokenBudget: budget, tokenCounter: tokenCounter)
            result = mergeMicroTurns(salient)
            let size = tokenCounter(result)
            if size > budget {
                throw LocalLLMHarnessError.protectedContentExceedsBudget(
                    estimatedTokens: size,
                    tokenBudget: budget
                )
            }
        }
        return result
    }

    // MARK: - Internal Stages

    private static func parseTurns(_ text: String) -> [Turn] {
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        var turns: [Turn] = []
        turns.reserveCapacity(lines.count)
        var start = 0
        while start < lines.count {
            let line = lines[start]
            let match = matchLabel(in: line)
            var end = start + 1
            while end < lines.count && matchLabel(in: lines[end]) == nil {
                end += 1
            }
            let prefix = match?.prefix ?? ""
            let speaker = match?.speaker ?? ""
            let firstBody = String(line.dropFirst(prefix.count))
            let body: String
            if end > start + 1 {
                var parts = [firstBody]
                parts.append(contentsOf: lines[(start + 1)..<end])
                body = parts.joined(separator: "\n")
            } else {
                body = firstBody
            }
            let isOpaque = (match == nil) || (end > start + 1)
            turns.append(
                Turn(
                    index: turns.count,
                    prefix: prefix,
                    speaker: speaker,
                    body: body,
                    protected: isOpaque,
                    preferred: false,
                    replyToPrevious: false
                )
            )
            start = end
        }
        return turns
    }

    private static func cleanTurns(_ turns: [Turn], trimSmallTalk: Bool) -> [Turn] {
        var marked: [Turn] = []
        marked.reserveCapacity(turns.count)
        var phrases: [String] = []
        phrases.reserveCapacity(turns.count)
        var previousCue = false

        for turn in turns {
            var body = turn.body
            if !turn.protected {
                body = replaceMatches(in: body, regex: stutterRegex, template: "$1")
                let noParen = replaceMatches(in: body, regex: parentheticalRegex, template: ", ")
                let cleaned = replaceMatches(in: noParen, regex: inlineFillerRegex, template: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !extractWords(cleaned).isEmpty {
                    body = cleaned
                }
            }
            let phrase = extractWords(body.lowercased()).joined(separator: " ")
            phrases.append(phrase)
            let strong = hasMatch(in: body, regex: strongRegex) || hasMatch(in: body, regex: questionRegex)
            let preferred = hasMatch(in: body, regex: weakRegex)
            let reply = previousCue && replies.contains(phrase)
            var updated = turn
            updated.body = body
            updated.protected = turn.protected || strong
            updated.preferred = preferred
            updated.replyToPrevious = reply
            marked.append(updated)
            previousCue = strong || preferred
        }

        var edges: Set<Int> = []
        if trimSmallTalk && !turns.isEmpty {
            for i in 0..<turns.count {
                if marked[i].protected || marked[i].replyToPrevious || !edgeChat.contains(phrases[i]) {
                    break
                }
                edges.insert(i)
            }
            for i in stride(from: turns.count - 1, through: 0, by: -1) {
                if marked[i].protected || marked[i].replyToPrevious || !edgeChat.contains(phrases[i]) {
                    break
                }
                edges.insert(i)
            }
        }

        var result: [Turn] = []
        result.reserveCapacity(marked.count)
        for (i, turn) in marked.enumerated() {
            if !(turn.protected || turn.replyToPrevious) && (edges.contains(i) || fillers.contains(phrases[i])) {
                continue
            }
            result.append(turn)
        }
        return result
    }

    private static func selectSalient(
        _ turns: [Turn],
        tokenBudget: Int,
        tokenCounter: (String) -> Int
    ) -> [Turn] {
        var termCounts: [[String: Int]] = []
        var termTotals: [Int] = []
        termCounts.reserveCapacity(turns.count)
        termTotals.reserveCapacity(turns.count)
        var df: [String: Int] = [:]

        for turn in turns {
            var counts: [String: Int] = [:]
            var total = 0
            for word in extractWords(turn.body.lowercased()) {
                counts[word, default: 0] += 1
                total += 1
            }
            for word in counts.keys {
                df[word, default: 0] += 1
            }
            termCounts.append(counts)
            termTotals.append(total)
        }

        let numTurns = Double(turns.count)
        var idf: [String: Double] = [:]
        idf.reserveCapacity(df.count)
        for (word, freq) in df {
            idf[word] = 1.0 + log((1.0 + numTurns) / (1.0 + Double(freq)))
        }

        var groups: [[Int]] = []
        for (i, turn) in turns.enumerated() {
            if turn.replyToPrevious && !groups.isEmpty {
                groups[groups.count - 1].append(i)
            } else {
                groups.append([i])
            }
        }

        struct RankedGroup {
            let notPreferred: Bool
            let negScore: Double
            let firstIndex: Int
            let indices: [Int]
            let tokens: Int
        }

        var kept: Set<Int> = []
        var usedTokens = 0
        var ranked: [RankedGroup] = []

        for group in groups {
            let joined = group.map { turns[$0].render() }.joined(separator: "\n") + "\n"
            let groupTokens = tokenCounter(joined)
            if group.contains(where: { turns[$0].protected }) {
                for idx in group { kept.insert(idx) }
                usedTokens += groupTokens
            } else {
                let first = group[0]
                let counts = termCounts[first]
                let total = max(1, termTotals[first])
                var sum = 0.0
                for (word, n) in counts {
                    sum += Double(n) * (idf[word] ?? 1.0)
                }
                let score = sum / Double(total)
                ranked.append(
                    RankedGroup(
                        notPreferred: !turns[first].preferred,
                        negScore: -score,
                        firstIndex: first,
                        indices: group,
                        tokens: groupTokens
                    )
                )
            }
        }

        ranked.sort { lhs, rhs in
            if lhs.notPreferred != rhs.notPreferred {
                return !lhs.notPreferred && rhs.notPreferred
            }
            if lhs.negScore != rhs.negScore {
                return lhs.negScore < rhs.negScore
            }
            return lhs.firstIndex < rhs.firstIndex
        }

        for entry in ranked {
            if usedTokens + entry.tokens <= tokenBudget {
                for idx in entry.indices { kept.insert(idx) }
                usedTokens += entry.tokens
            }
        }

        var out: [Turn] = []
        out.reserveCapacity(kept.count)
        for (i, turn) in turns.enumerated() where kept.contains(i) {
            out.append(turn)
        }
        return out
    }

    private static func mergeMicroTurns(_ turns: [Turn]) -> String {
        var lines: [[String]] = []
        lines.reserveCapacity(turns.count)
        var previous: Turn?
        for turn in turns {
            let micro = !turn.speaker.isEmpty
                && !turn.body.contains("\n")
                && turn.body.split(whereSeparator: \.isWhitespace).count <= 12
            if micro, let prev = previous, prev.speaker == turn.speaker, prev.index + 1 == turn.index {
                lines[lines.count - 1].append(turn.body)
            } else {
                lines.append([turn.render()])
            }
            previous = micro ? turn : nil
        }
        return lines.map { $0.joined(separator: " ") }.joined(separator: "\n")
    }

    // MARK: - Helpers

    private static func matchLabel(in line: String) -> (prefix: String, speaker: String)? {
        let range = NSRange(line.startIndex..., in: line)
        guard let match = labelRegex.firstMatch(in: line, range: range),
              let fullRange = Range(match.range, in: line),
              let speakerRange = Range(match.range(at: 1), in: line)
        else { return nil }
        return (String(line[fullRange]), String(line[speakerRange]))
    }

    private static func hasMatch(in text: String, regex: NSRegularExpression) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }

    private static func replaceMatches(in text: String, regex: NSRegularExpression, template: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    private static func extractWords(_ text: String) -> [String] {
        var words: [String] = []
        let scalars = Array(text.unicodeScalars)
        var current = String.UnicodeScalarView()
        let count = scalars.count
        var i = 0
        while i < count {
            let s = scalars[i]
            if CharacterSet.alphanumerics.contains(s) {
                current.append(s)
            } else if (s == "'" || s == "\u{2019}"),
                      !current.isEmpty,
                      i + 1 < count,
                      CharacterSet.alphanumerics.contains(scalars[i + 1])
            {
                current.append(s)
            } else if !current.isEmpty {
                words.append(String(current))
                current.removeAll(keepingCapacity: true)
            }
            i += 1
        }
        if !current.isEmpty {
            words.append(String(current))
        }
        return words
    }
}
