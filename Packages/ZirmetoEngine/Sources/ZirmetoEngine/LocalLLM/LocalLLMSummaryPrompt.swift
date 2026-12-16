import Foundation

/// Deterministically prepared transcript ready for `LocalLLMSummaryHarness` and `LocalLLMTitleEngine`.
public struct CompiledTranscript: Equatable, Sendable {
    public let text: String
    public let speakers: [String]
    public let language: String
    public let languageName: String
    public let estimatedTokens: Int
    public let compressed: Bool
    public let originalEstimatedTokens: Int

    public init(
        text: String,
        speakers: [String],
        language: String,
        languageName: String,
        estimatedTokens: Int,
        compressed: Bool,
        originalEstimatedTokens: Int
    ) {
        self.text = text
        self.speakers = speakers
        self.language = language
        self.languageName = languageName
        self.estimatedTokens = estimatedTokens
        self.compressed = compressed
        self.originalEstimatedTokens = originalEstimatedTokens
    }
}

/// `strict-v3` grounded summary prompt builder, speaker roster extractor, language detector, and transcript compiler.
public enum LocalLLMSummaryPrompt {
    public static let requiredHeadings: [String] = [
        "# Meeting Summary",
        "## Overview",
        "## Key Points",
        "## Decisions",
        "## Action Items",
        "## Open Questions",
        "## Next Step",
    ]

    public static let zirmetoTemplate: String = """
    Template:

    # Meeting Summary

    ## Overview

    One short paragraph covering the purpose of the meeting, the main outcome, and the current status.

    ## Key Points

    - Point 1
    - Point 2
    - Point 3

    ## Decisions

    - Decision 1
    - Decision 2

    ## Action Items

    - [ ] Owner - action item, due date if known
    - [ ] Owner - action item, due date if known

    ## Open Questions

    - Question 1
    - Question 2

    ## Next Step

    One short paragraph describing the most likely immediate follow-up.
    """

    private static let ignoredSpeakerLabels: Set<String> = [
        "http", "https", "note", "date", "time", "subject", "title",
    ]

    private static let languageMarkers: [(code: String, markers: Set<String>)] = [
        ("en", ["the", "and", "is", "are", "was", "with", "that", "this", "have", "you", "we", "they", "what", "which"]),
        ("it", ["il", "della", "che", "non", "sono", "gli", "delle", "anche", "perché", "questo", "abbiamo", "cioè", "allora", "però"]),
        ("fr", ["les", "des", "est", "une", "avec", "pour", "nous", "vous", "dans", "pas", "c'est", "être", "sont", "cette", "alors"]),
        ("de", ["der", "die", "das", "und", "ist", "nicht", "ich", "wir", "sie", "mit", "auch", "auf", "für", "eine", "dass", "haben"]),
        ("es", ["el", "los", "las", "y", "es", "una", "con", "para", "por", "pero", "está", "están", "hay", "también", "nosotros", "muy"]),
        ("pt", ["os", "não", "uma", "com", "para", "isso", "está", "você", "são", "também", "então", "muito", "nós", "já"]),
    ]

    private static let languageNames: [String: String] = [
        "en": "English",
        "it": "Italian",
        "fr": "French",
        "de": "German",
        "es": "Spanish",
        "pt": "Portuguese",
        "ja": "Japanese",
        "zh": "Chinese",
        "ko": "Korean",
    ]

    /// Conservative UTF-8 byte upper-bound token estimator matching `summary_harness.py`.
    public static func estimateTokens(_ text: String) -> Int {
        text.utf8.count
    }

    /// Extracts canonical speaker labels in order of first appearance (Unicode & apostrophe aware).
    public static func extractSpeakers(from transcript: String, maxSpeakers: Int = 24) -> [String] {
        guard maxSpeakers > 0 else { return [] }
        var seen: [String] = []
        var seenFolded: Set<String> = []

        for rawLine in transcript.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            var slice = rawLine.drop(while: { $0 == " " || $0 == "\t" })
            // Optional leading timestamp: [MM:SS] or [HH:MM:SS]
            if slice.first == "[", let closeIdx = slice.firstIndex(of: "]") {
                let inside = slice[slice.index(after: slice.startIndex)..<closeIdx]
                if isTimestamp(inside) {
                    slice = slice[slice.index(after: closeIdx)...].drop(while: { $0 == " " || $0 == "\t" })
                }
            }

            guard let colonIdx = slice.firstIndex(of: ":") else { continue }
            let afterColon = slice[slice.index(after: colonIdx)...]
            // Require whitespace followed by at least one non-whitespace character after ':'
            guard let firstAfter = afterColon.first, firstAfter == " " || firstAfter == "\t" else { continue }
            let rest = afterColon.drop(while: { $0 == " " || $0 == "\t" })
            guard !rest.isEmpty else { continue }

            let rawLabel = String(slice[..<colonIdx])
            let normalized = rawLabel.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !normalized.isEmpty, normalized.count <= 48 else { continue }
            guard let firstScalar = normalized.unicodeScalars.first,
                  CharacterSet.letters.contains(firstScalar) else { continue }
            guard isValidSpeakerLabel(normalized) else { continue }

            let folded = normalized.lowercased()
            if ignoredSpeakerLabels.contains(folded) { continue }
            if seenFolded.insert(folded).inserted {
                seen.append(normalized)
                if seen.count >= maxSpeakers { break }
            }
        }
        return seen
    }

    private static func isTimestamp(_ s: Substring) -> Bool {
        let parts = s.split(separator: ":")
        guard parts.count == 2 || parts.count == 3 else { return false }
        return parts.allSatisfy { !$0.isEmpty && $0.count <= 2 && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }
    }

    private static func isValidSpeakerLabel(_ label: String) -> Bool {
        for scalar in label.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar)
                || scalar == " "
                || scalar == "."
                || scalar == "'"
                || scalar == "\u{2019}"
                || scalar == "-"
                || scalar == "/"
                || scalar == "_"
            {
                continue
            }
            return false
        }
        return true
    }

    /// Best-guess primary transcript language code (EN/IT/FR/DE/ES/PT or CJK), or `nil` if unclear.
    public static func detectLanguage(from text: String, maxWords: Int = 5000) -> String? {
        // Check CJK scripts first on a bounded prefix
        var hiraganaKatakana = 0
        var hangul = 0
        var han = 0
        var nonSpace = 0
        for scalar in text.unicodeScalars.prefix(8000) {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { continue }
            nonSpace += 1
            let v = scalar.value
            if (0x3040...0x30FF).contains(v) {
                hiraganaKatakana += 1
            } else if (0xAC00...0xD7AF).contains(v) {
                hangul += 1
            } else if (0x3400...0x4DBF).contains(v) || (0x4E00...0x9FFF).contains(v) {
                han += 1
            }
        }
        if nonSpace > 0 {
            if hiraganaKatakana >= 4 { return "ja" }
            if hangul >= 4 && hangul * 3 >= nonSpace { return "ko" }
            if han >= 6 && (han + hiraganaKatakana) * 2 >= nonSpace { return "zh" }
        }

        var counts: [String: Int] = [:]
        var seenWords = 0
        var current = ""
        current.reserveCapacity(24)

        func flushWord() {
            guard !current.isEmpty else { return }
            let word = current.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
            current.removeAll(keepingCapacity: true)
            seenWords += 1
            for (code, markers) in languageMarkers where markers.contains(word) {
                counts[code, default: 0] += 1
            }
        }

        for scalar in text.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "'" || scalar == "\u{2019}" {
                current.unicodeScalars.append(scalar)
            } else {
                flushWord()
                if seenWords >= maxWords { break }
            }
        }
        if seenWords < maxWords { flushWord() }

        let ranked = counts.sorted { lhs, rhs in
            lhs.value != rhs.value ? lhs.value > rhs.value : lhs.key < rhs.key
        }
        guard let best = ranked.first else { return nil }
        let runnerUp = ranked.count > 1 ? ranked[1].value : 0
        if best.value < 5 || Double(best.value) < 1.2 * Double(runnerUp) {
            return nil
        }
        return best.key
    }

    public static func languageName(for code: String?) -> String? {
        guard let raw = code?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let capitalized = raw.prefix(1).uppercased() + raw.dropFirst().lowercased()
        if languageNames.values.contains(capitalized) {
            return capitalized
        }
        let prefix = raw.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init)?.lowercased() ?? raw.lowercased()
        return languageNames[prefix]
    }

    /// Builds the `strict-v3` grounded summary system prompt.
    public static func buildSummarySystemPrompt(speakers: [String], languageName: String) -> String {
        let rosterLine: String = speakers.isEmpty
            ? "Use only speaker labels present in the transcript, or 'Unassigned' if unclear."
            : "Known speakers (use these exact labels when attributing commitments): \(speakers.joined(separator: ", "))."

        return """
        You are a precise meeting-summary editor. Given a meeting transcript, write a faithful, \
        concise Markdown summary that follows the template below verbatim.

        Rules:
        - Preserve EVERY heading verbatim and in the exact order shown.
        - Write all body text in the primary language of the transcript (\(languageName)), while keeping the 7 English headings verbatim.
        - Grounding (CRITICAL): state ONLY facts, numbers, dates, decisions, and names explicitly present in the transcript. Never invent, extrapolate, or assume unstated details.
        - Speakers: \(rosterLine)
        - Decisions & Reversals: list concrete agreements and choices. If an earlier proposal is later cancelled, postponed, or reversed, record ONLY the final outcome (briefly noting the change) — never list cancelled plans as active decisions or tasks.
        - Action Items: list ONLY concrete tasks that a speaker explicitly agreed to do or was explicitly asked and accepted to do (`- [ ] Owner - action item, due date if stated`). If no concrete tasks were explicitly committed, write `None.` — NEVER infer or invent tasks from general discussion.
        - Coverage: read through the entire transcript including the wrap-up so late decisions and commitments are not missed.
        - If a section has no grounded content, write `None.` on a single line under its heading. Never omit a heading.
        - Output ONLY the filled Markdown starting with `# Meeting Summary`. No preamble, no commentary, no code fences.

        \(zirmetoTemplate)
        """
    }

    /// Deterministically trims text (70% head / 30% tail) to fit `maxTokens` using O(N log N) scalar indexing.
    public static func trimToTokenBudget(
        _ text: String,
        maxTokens: Int,
        countTokens: (String) -> Int = estimateTokens
    ) -> String {
        guard maxTokens > 0 else { return "" }
        if countTokens(text) <= maxTokens { return text }

        let scalars = Array(text.unicodeScalars)
        let marker = "\n\n[... middle omitted to fit context budget ...]\n\n"
        let markerTokens = countTokens(marker)

        if maxTokens <= markerTokens + 8 {
            var lo = 0
            var hi = scalars.count
            var best = ""
            while lo <= hi {
                let mid = (lo + hi) / 2
                let cand = String(String.UnicodeScalarView(scalars[0..<mid]))
                if countTokens(cand) <= maxTokens {
                    best = cand
                    lo = mid + 1
                } else {
                    hi = mid - 1
                }
            }
            return best.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var lo = 0
        var hi = scalars.count
        var best = ""
        while lo <= hi {
            let mid = (lo + hi) / 2
            let headLen = Int(Double(mid) * 0.7)
            let tailLen = mid - headLen
            let head = String(String.UnicodeScalarView(scalars[0..<headLen]))
                .replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
            let cand: String
            if tailLen > 0 {
                let tail = String(String.UnicodeScalarView(scalars[(scalars.count - tailLen)..<scalars.count]))
                    .replacingOccurrences(of: #"^\s+"#, with: "", options: .regularExpression)
                cand = "\(head)\(marker)\(tail)"
            } else {
                cand = head
            }
            if countTokens(cand) <= maxTokens {
                best = cand
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return best.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Compiles a transcript with zero-overhead pass-through when it fits within `ctxSize`.
    public static func compileTranscript(
        _ transcript: String,
        ctxSize: Int = 24576,
        maxOutputTokens: Int = 1600,
        promptOverheadTokens: Int? = nil,
        tokenCounter: ((String) -> Int)? = nil
    ) throws -> CompiledTranscript {
        let counter = tokenCounter ?? estimateTokens
        let cleaned = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let speakers = extractSpeakers(from: cleaned)
        let lang = detectLanguage(from: cleaned) ?? "unknown"
        let langName = languageName(for: lang) ?? "the same language as the transcript"
        let origTokens = counter(cleaned)

        let measuredOverhead = counter(buildSummarySystemPrompt(speakers: speakers, languageName: langName))
            + counter("Transcript:\n\n")
            + 128
        let effectiveOverhead = promptOverheadTokens.map { max($0, measuredOverhead) } ?? measuredOverhead
        let safeBudget = ctxSize - maxOutputTokens - effectiveOverhead
        guard safeBudget > 0 else {
            throw LocalLLMHarnessError.insufficientContextBudget(
                ctxSize: ctxSize,
                requiredTokens: maxOutputTokens + effectiveOverhead
            )
        }

        if origTokens <= safeBudget {
            return CompiledTranscript(
                text: cleaned,
                speakers: speakers,
                language: lang,
                languageName: langName,
                estimatedTokens: origTokens,
                compressed: false,
                originalEstimatedTokens: origTokens
            )
        }

        let finalText = try LocalLLMTranscriptCompressor.compressPreservingDecisions(
            cleaned,
            tokenBudget: safeBudget,
            countTokens: counter,
            language: lang
        )
        return CompiledTranscript(
            text: finalText,
            speakers: speakers,
            language: lang,
            languageName: langName,
            estimatedTokens: counter(finalText),
            compressed: true,
            originalEstimatedTokens: origTokens
        )
    }

    /// Builds the `strict-v3` single-pass summary messages.
    public static func buildSummaryMessages(compiled: CompiledTranscript) -> [LocalLLMChatMessage] {
        let systemPrompt = buildSummarySystemPrompt(speakers: compiled.speakers, languageName: compiled.languageName)
        return [
            LocalLLMChatMessage(role: .system, content: systemPrompt),
            LocalLLMChatMessage(role: .user, content: "Transcript:\n\n\(compiled.text)"),
        ]
    }

    /// Builds the bounded single-pass surgical repair messages when verification fails.
    public static func buildRepairMessages(
        compiled: CompiledTranscript,
        draft: String,
        verification: SummaryVerification,
        ctxSize: Int = 24576,
        maxOutputTokens: Int = 1600,
        framingOverheadTokens: Int = 300,
        tokenCounter: ((String) -> Int)? = nil
    ) throws -> [LocalLLMChatMessage] {
        let counter = tokenCounter ?? estimateTokens
        let issues = verification.reasons.joined(separator: "; ")
        let systemPrompt =
            "You are repairing a meeting summary that failed structural validation. " +
            "Output ONLY the corrected Markdown following all 7 verbatim headings in exact order: " +
            requiredHeadings.joined(separator: ", ") +
            ". Stay strictly grounded in the transcript, eliminate any repetition loops, " +
            "and write the body in \(compiled.languageName). Do not invent details."

        let fixedTokens = counter(systemPrompt) + counter(issues) + framingOverheadTokens
        let availableTokens = ctxSize - maxOutputTokens - fixedTokens
        guard availableTokens > 0 else {
            throw LocalLLMHarnessError.insufficientContextBudget(
                ctxSize: ctxSize,
                requiredTokens: maxOutputTokens + fixedTokens
            )
        }

        let sourceText = try LocalLLMTranscriptCompressor.compressPreservingDecisions(
            compiled.text,
            tokenBudget: availableTokens,
            countTokens: counter,
            language: compiled.language
        )
        let remainingForDraft = availableTokens - counter(sourceText)
        let draftBudget = remainingForDraft >= 64 ? min(1500, remainingForDraft) : 0
        let boundedDraft = draftBudget > 0
            ? trimToTokenBudget(draft.trimmingCharacters(in: .whitespacesAndNewlines), maxTokens: draftBudget, countTokens: counter)
            : ""

        let userPrompt: String
        if !boundedDraft.isEmpty {
            userPrompt = "Validation issues to fix: \(issues)\n\nPrevious draft:\n\(boundedDraft)\n\nSource transcript:\n\(sourceText)"
        } else {
            userPrompt = "Validation issues to fix: \(issues)\n\nSource transcript:\n\(sourceText)"
        }
        return [
            LocalLLMChatMessage(role: .system, content: systemPrompt),
            LocalLLMChatMessage(role: .user, content: userPrompt),
        ]
    }
}
