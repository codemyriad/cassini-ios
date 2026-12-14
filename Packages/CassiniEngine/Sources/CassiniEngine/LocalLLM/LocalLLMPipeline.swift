import Foundation

/// End-to-end result of running the model-agnostic local LLM summary + 2-stage progressive title pipeline.
public struct LocalLLMPipelineResult: Equatable, Sendable {
    public let model: String
    public let language: String
    public let speakers: [String]
    public let compressed: Bool
    public let estimatedPromptTokens: Int
    public let instantTitle: String
    public let refinedTitle: String?
    public let titleCandidates: [String]
    public let summary: LocalLLMSummaryResult

    public init(
        model: String,
        language: String,
        speakers: [String],
        compressed: Bool,
        estimatedPromptTokens: Int,
        instantTitle: String,
        refinedTitle: String?,
        titleCandidates: [String],
        summary: LocalLLMSummaryResult
    ) {
        self.model = model
        self.language = language
        self.speakers = speakers
        self.compressed = compressed
        self.estimatedPromptTokens = estimatedPromptTokens
        self.instantTitle = instantTitle
        self.refinedTitle = refinedTitle
        self.titleCandidates = titleCandidates
        self.summary = summary
    }
}

/// Orchestrates transcript compilation, optional Stage 1 instant title, `strict-v3` summary with
/// 0-overhead verifier/conditional single-pass repair, and Stage 2 refined 3-candidate title selection.
public enum LocalLLMPipeline {
    public static func run(
        backend: any LocalLLMBackend,
        transcript: String,
        config: LocalLLMRuntimeConfig,
        maxSummaryTokens: Int = 1600,
        runInstantTitle: Bool = true,
        onInstantTitle: (@Sendable (String) -> Void)? = nil
    ) async throws -> LocalLLMPipelineResult {
        let counter: (String) -> Int = { text in
            if let exact = backend.countTokens(text), exact >= 0 { return exact }
            return LocalLLMSummaryPrompt.estimateTokens(text)
        }

        let effectiveMaxTokens = config.effectiveMaxTokens(baseMaxTokens: maxSummaryTokens)
        let compiled = try LocalLLMSummaryPrompt.compileTranscript(
            transcript,
            ctxSize: config.ctxSize,
            maxOutputTokens: effectiveMaxTokens,
            tokenCounter: counter
        )

        var precomputedInstant: (title: String, elapsedMs: Int)?
        if runInstantTitle {
            let stage1 = try await LocalLLMTitleEngine.generateInstantTitle(
                backend: backend,
                compiled: compiled,
                ctxSize: config.ctxSize,
                tokenCounter: counter
            )
            precomputedInstant = stage1
            if !stage1.title.isEmpty {
                onInstantTitle?(stage1.title)
            }
        }

        let summaryResult = try await LocalLLMSummaryHarness.summarize(
            backend: backend,
            compiled: compiled,
            ctxSize: config.ctxSize,
            maxTokens: maxSummaryTokens,
            temperature: config.temperature,
            thinkingBudget: config.thinkingBudget,
            tokenCounter: counter
        )

        let titleResult = try await LocalLLMTitleEngine.generateTitles(
            backend: backend,
            compiled: compiled,
            summaryMarkdown: summaryResult.summaryMarkdown,
            ctxSize: config.ctxSize,
            tokenCounter: counter,
            runInstantTitle: false,
            precomputedInstant: precomputedInstant
        )

        return LocalLLMPipelineResult(
            model: backend.modelName,
            language: compiled.language,
            speakers: compiled.speakers,
            compressed: compiled.compressed,
            estimatedPromptTokens: compiled.estimatedTokens,
            instantTitle: titleResult.instantTitle,
            refinedTitle: titleResult.refinedTitle,
            titleCandidates: titleResult.candidates,
            summary: summaryResult
        )
    }
}
