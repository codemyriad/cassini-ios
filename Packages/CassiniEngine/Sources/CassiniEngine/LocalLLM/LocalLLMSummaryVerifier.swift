import Foundation

/// Result of verifying a Markdown summary against the Cassini 7-heading contract.
public struct SummaryVerification: Equatable, Sendable {
    public let ok: Bool
    public let missingHeadings: [String]
    public let duplicateHeadings: [String]
    public let outOfOrder: Bool
    public let truncated: Bool
    public let degenerateLoop: String?
    public let echoedTemplatePlaceholders: Bool
    public let reasons: [String]

    public init(
        ok: Bool,
        missingHeadings: [String],
        duplicateHeadings: [String] = [],
        outOfOrder: Bool,
        truncated: Bool,
        degenerateLoop: String?,
        echoedTemplatePlaceholders: Bool = false,
        reasons: [String]
    ) {
        self.ok = ok
        self.missingHeadings = missingHeadings
        self.duplicateHeadings = duplicateHeadings
        self.outOfOrder = outOfOrder
        self.truncated = truncated
        self.degenerateLoop = degenerateLoop
        self.echoedTemplatePlaceholders = echoedTemplatePlaceholders
        self.reasons = reasons
    }
}

/// Output of `LocalLLMSummaryHarness.summarize(...)`.
public struct LocalLLMSummaryResult: Equatable, Sendable {
    public let summaryMarkdown: String
    public let verification: SummaryVerification
    public let repaired: Bool
    public let passes: Int
    public let promptTokens: Int
    public let completionTokens: Int
    public let elapsedMs: Int

    public init(
        summaryMarkdown: String,
        verification: SummaryVerification,
        repaired: Bool,
        passes: Int,
        promptTokens: Int,
        completionTokens: Int,
        elapsedMs: Int
    ) {
        self.summaryMarkdown = summaryMarkdown
        self.verification = verification
        self.repaired = repaired
        self.passes = passes
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.elapsedMs = elapsedMs
    }
}

/// Sanitizer, structural 7-heading verifier, placeholder-echo detector, and repetition-loop detector.
public enum LocalLLMSummaryVerifier {
    private static let ansiPattern = #"\x1b\[[0-9;]*[A-Za-z]"#
    private static let closedReasoningPatterns: [String] = [
        #"(?is)\[Start thinking\].*?\[End thinking\]\s*"#,
        #"(?is)<think>.*?</think>\s*"#,
        #"(?is)<thought>.*?</thought>\s*"#,
        #"(?is)<\|thought\|>.*?<\|/thought\|>\s*"#,
        #"(?s)(?:<\|message_model\|>)?<\|content_thinking\|>.*?(?:<\|end_message\|>|<\|content_text\|>)\s*"#,
    ]
    private static let unclosedReasoningPattern =
        #"(?is)(?:\[Start thinking\]|<think>|<thought>|<\|thought\|>|(?:<\|message_model\|>)?<\|content_thinking\|>).*\z"#
    private static let specialTokensPattern =
        #"<\|(?:message_model|content_text|end_message|content_model_end_sampling)\|>\s*"#
    private static let codeFenceStartPattern = #"(?i)^\s*```(?:markdown|md|json)?\s*\n?"#
    private static let codeFenceEndPattern = #"\n?\s*```\s*$"#
    private static let placeholderLinePattern =
        #"(?i)^(?:- (?:Point|Decision|Question) \d+|- \[ \] Owner - action item, due date if known|One short paragraph covering the purpose of the meeting, the main outcome, and the current status\.|One short paragraph describing the most likely immediate follow-up\.)$"#

    /// Strips reasoning traces (`<think>`, `<thought>`, `[Start thinking]`, `<|thought|>`, `<|content_thinking|>`)
    /// and outer Markdown/JSON code fences.
    public static func stripReasoningAndFences(_ raw: String, structured: Bool = false) -> String {
        var text = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        text = text.replacingOccurrences(of: ansiPattern, with: "", options: .regularExpression)
        for pattern in closedReasoningPatterns {
            text = text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        text = text.replacingOccurrences(of: unclosedReasoningPattern, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: specialTokensPattern, with: "", options: .regularExpression)
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        if text.range(of: codeFenceStartPattern, options: .regularExpression) != nil {
            if let startRange = text.range(of: codeFenceStartPattern, options: .regularExpression) {
                text.removeSubrange(startRange)
            }
            if let endRange = text.range(of: codeFenceEndPattern, options: .regularExpression) {
                text.removeSubrange(endRange)
            }
        }
        _ = structured
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Strips reasoning blocks, code fences, and any prose preamble before `# Meeting Summary`.
    public static func sanitizeSummary(_ raw: String) -> String {
        var text = stripReasoningAndFences(raw, structured: false)
        if let headingRange = text.range(of: #"(?:^|\n)(# Meeting Summary[ \t]*(?:\n|$))"#, options: .regularExpression) {
            let matched = text[headingRange]
            if let hashIdx = matched.firstIndex(of: "#") {
                text = String(text[hashIdx...])
            }
        } else if let idx = text.range(of: "# Meeting Summary")?.lowerBound, idx > text.startIndex {
            text = String(text[idx...])
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Detects degenerate repetition loops:
    /// - 4+ identical non-trivial lines (>= 24 chars, excluding `None.` and required headings)
    /// - 3+ consecutive back-to-back repetitions of a 4..24 word span
    public static func detectRepetitionLoop(_ text: String) -> String? {
        let requiredLower = Set(LocalLLMSummaryPrompt.requiredHeadings.map { $0.lowercased() })
        var lineCounts: [String: Int] = [:]
        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 24 else { continue }
            let normalized = trimmed.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
            if normalized == "none." || requiredLower.contains(normalized) { continue }
            let count = (lineCounts[normalized] ?? 0) + 1
            lineCounts[normalized] = count
            if count >= 4 {
                return "repeated line \(count)x"
            }
        }

        let words = extractWordsLowercased(text)
        let n = words.count
        if n >= 12 {
            let maxSpan = min(24, n / 3)
            for span in 4...maxSpan {
                let limit = n - span * 3
                var i = 0
                while i <= limit {
                    if words[i] == words[i + span] && words[i] == words[i + span * 2] {
                        var matches = true
                        var k = 1
                        while k < span {
                            if words[i + k] != words[i + span + k] || words[i + k] != words[i + span * 2 + k] {
                                matches = false
                                break
                            }
                            k += 1
                        }
                        if matches {
                            return "consecutive \(span)-word repetition loop (3x+)"
                        }
                    }
                    i += 1
                }
            }
        }
        return nil
    }

    /// Returns true if any line echoes a literal prompt template placeholder unchanged.
    public static func containsTemplatePlaceholder(_ text: String) -> Bool {
        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.range(of: placeholderLinePattern, options: .regularExpression) != nil {
                return true
            }
        }
        return false
    }

    /// Verifies a Markdown summary against all 7 required headings, non-empty bodies, truncation,
    /// repetition loops, and template placeholder echoes.
    public static func verify(
        _ summaryMarkdown: String,
        finishReason: String = "stop"
    ) -> SummaryVerification {
        var reasons: [String] = []
        let truncated = finishReason == "length"
        if truncated {
            reasons.append("finish_reason=length (output truncated)")
        }

        let required = LocalLLMSummaryPrompt.requiredHeadings
        let requiredSet = Set(required)
        let lines = summaryMarkdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        var foundPositions: [(heading: String, index: Int)] = []

        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("#") else { continue }
            let normalized = trimmed.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if requiredSet.contains(normalized) {
                foundPositions.append((normalized, idx))
            }
        }

        let foundNames = foundPositions.map(\.heading)
        let foundCounts = Dictionary(grouping: foundNames, by: { $0 }).mapValues(\.count)
        let missing = required.filter { foundCounts[$0] == nil }
        if !missing.isEmpty {
            reasons.append("missing headings: \(missing.joined(separator: ", "))")
        }

        let dupes = required.filter { (foundCounts[$0] ?? 0) > 1 }
        if !dupes.isEmpty {
            reasons.append("duplicate headings: \(dupes.joined(separator: ", "))")
        }

        var firstIndex: [String: Int] = [:]
        for entry in foundPositions where firstIndex[entry.heading] == nil {
            firstIndex[entry.heading] = entry.index
        }
        let presentInOrder = required.filter { firstIndex[$0] != nil }
        var outOfOrder = false
        if presentInOrder.count >= 2 {
            for i in 0..<(presentInOrder.count - 1) {
                if firstIndex[presentInOrder[i]]! > firstIndex[presentInOrder[i + 1]]! {
                    outOfOrder = true
                    break
                }
            }
        }
        if outOfOrder {
            reasons.append("required headings out of order")
        }

        let sectionHeadings = Array(required.dropFirst())
        if missing.isEmpty && dupes.isEmpty && !outOfOrder {
            var emptySections: [String] = []
            var nonTrivialSections = 0
            for (i, heading) in sectionHeadings.enumerated() {
                let startLine = firstIndex[heading]! + 1
                let endLine = (i + 1 < sectionHeadings.count) ? firstIndex[sectionHeadings[i + 1]]! : lines.count
                let body = lines[startLine..<endLine].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if body.isEmpty {
                    emptySections.append(heading)
                } else {
                    let folded = body.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    if folded != "none" {
                        nonTrivialSections += 1
                    }
                }
            }
            if !emptySections.isEmpty {
                reasons.append("empty sections: \(emptySections.joined(separator: ", "))")
            } else if nonTrivialSections == 0 {
                reasons.append("all sections are 'None.' with no summary content")
            }
        } else if summaryMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).count < 80 {
            reasons.append("summary too short (<80 chars)")
        }

        let loopReason = detectRepetitionLoop(summaryMarkdown)
        if let loopReason {
            reasons.append("degenerate loop: \(loopReason)")
        }

        let echoed = containsTemplatePlaceholder(summaryMarkdown)
        if echoed {
            reasons.append("template placeholders echoed")
        }

        return SummaryVerification(
            ok: reasons.isEmpty,
            missingHeadings: missing,
            duplicateHeadings: dupes,
            outOfOrder: outOfOrder,
            truncated: truncated,
            degenerateLoop: loopReason,
            echoedTemplatePlaceholders: echoed,
            reasons: reasons
        )
    }

    private static func extractWordsLowercased(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        current.reserveCapacity(16)
        for scalar in text.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                words.append(current.lowercased())
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            words.append(current.lowercased())
        }
        return words
    }
}

/// Model-agnostic single-pass summary harness with 0-overhead happy path and conditional 1-pass surgical repair.
public enum LocalLLMSummaryHarness {
    public static func summarize(
        backend: any LocalLLMBackend,
        compiled: CompiledTranscript,
        ctxSize: Int = 24576,
        maxTokens: Int = 1600,
        temperature: Double = 0.0,
        thinkingBudget: Int? = 0,
        tokenCounter: ((String) -> Int)? = nil
    ) async throws -> LocalLLMSummaryResult {
        let counter: (String) -> Int = tokenCounter ?? { text in
            if let exact = backend.countTokens(text), exact >= 0 {
                return exact
            }
            return LocalLLMSummaryPrompt.estimateTokens(text)
        }

        let extraReasoning = (thinkingBudget ?? 0) > 0 ? (thinkingBudget ?? 0) : 0
        let effectiveMaxTokens = maxTokens + extraReasoning

        let measuredOverhead = counter(
            LocalLLMSummaryPrompt.buildSummarySystemPrompt(
                speakers: compiled.speakers,
                languageName: compiled.languageName
            )
        ) + counter("Transcript:\n\n") + 128

        let safeBudget = ctxSize - effectiveMaxTokens - measuredOverhead
        guard safeBudget > 0 else {
            throw LocalLLMHarnessError.insufficientContextBudget(
                ctxSize: ctxSize,
                requiredTokens: effectiveMaxTokens + measuredOverhead
            )
        }

        var working = compiled
        if counter(working.text) > safeBudget {
            let recompressed = try LocalLLMTranscriptCompressor.compressPreservingDecisions(
                working.text,
                tokenBudget: safeBudget,
                countTokens: counter,
                language: working.language
            )
            working = CompiledTranscript(
                text: recompressed,
                speakers: working.speakers,
                language: working.language,
                languageName: working.languageName,
                estimatedTokens: counter(recompressed),
                compressed: true,
                originalEstimatedTokens: working.originalEstimatedTokens
            )
        }

        let messages = LocalLLMSummaryPrompt.buildSummaryMessages(compiled: working)
        let resp1 = try await backend.complete(
            LocalLLMCompletionRequest(
                messages: messages,
                maxTokens: effectiveMaxTokens,
                temperature: temperature,
                thinkingBudget: thinkingBudget,
                repeatPenalty: nil
            )
        )
        let summary1 = LocalLLMSummaryVerifier.sanitizeSummary(resp1.content)
        let ver1 = LocalLLMSummaryVerifier.verify(summary1, finishReason: resp1.finishReason)

        if ver1.ok {
            return LocalLLMSummaryResult(
                summaryMarkdown: summary1,
                verification: ver1,
                repaired: false,
                passes: 1,
                promptTokens: resp1.promptTokens,
                completionTokens: resp1.completionTokens,
                elapsedMs: resp1.elapsedMs
            )
        }

        let repairMessages = try LocalLLMSummaryPrompt.buildRepairMessages(
            compiled: working,
            draft: summary1,
            verification: ver1,
            ctxSize: ctxSize,
            maxOutputTokens: effectiveMaxTokens,
            tokenCounter: counter
        )
        let resp2 = try await backend.complete(
            LocalLLMCompletionRequest(
                messages: repairMessages,
                maxTokens: effectiveMaxTokens,
                temperature: 0.0,
                thinkingBudget: thinkingBudget,
                repeatPenalty: ver1.degenerateLoop != nil ? 1.12 : nil
            )
        )
        let summary2 = LocalLLMSummaryVerifier.sanitizeSummary(resp2.content)
        let ver2 = LocalLLMSummaryVerifier.verify(summary2, finishReason: resp2.finishReason)

        let useRepaired = ver2.ok || ver2.reasons.count < ver1.reasons.count
        return LocalLLMSummaryResult(
            summaryMarkdown: useRepaired ? summary2 : summary1,
            verification: useRepaired ? ver2 : ver1,
            repaired: useRepaired,
            passes: 2,
            promptTokens: resp1.promptTokens + resp2.promptTokens,
            completionTokens: resp1.completionTokens + resp2.completionTokens,
            elapsedMs: resp1.elapsedMs + resp2.elapsedMs
        )
    }
}
