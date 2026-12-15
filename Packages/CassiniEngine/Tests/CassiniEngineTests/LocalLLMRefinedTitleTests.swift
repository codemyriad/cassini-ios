import Foundation
import Synchronization
import Testing
@testable import CassiniEngine

/// `title-v2-hybrid` (D-1488): the grounded prompt, the transcript anchor and the choice of `best_title`.
@Suite struct LocalLLMRefinedTitleTests {
    private final class Backend: LocalLLMBackend {
        let modelName = "stub"
        let reply: String
        let finishReason: String
        let requests = Mutex<[LocalLLMCompletionRequest]>([])
        init(_ reply: String, finishReason: String = "stop") { self.reply = reply; self.finishReason = finishReason }
        func complete(_ request: LocalLLMCompletionRequest) async throws -> LocalLLMCompletionResponse {
            requests.withLock { $0.append(request) }
            return LocalLLMCompletionResponse(content: reply, finishReason: finishReason)
        }
    }

    private func compiled(_ text: String) -> CompiledTranscript {
        CompiledTranscript(text: text, speakers: ["Elena", "Marco"], language: "en", languageName: "English",
                           estimatedTokens: 0, compressed: false, originalEstimatedTokens: 0)
    }

    private func refine(_ reply: String, finishReason: String = "stop", instant: String = "", summary: String = "The rollout.",
                        transcript: String = "Elena: The Harbor rollout.", ctxSize: Int = 16384)
        async throws -> (result: LocalLLMTitleResult, request: LocalLLMCompletionRequest) {
        let backend = Backend(reply, finishReason: finishReason)
        let result = try await LocalLLMTitleEngine.generateTitles(
            backend: backend, compiled: compiled(transcript), summaryMarkdown: summary, ctxSize: ctxSize,
            precomputedInstant: (instant, 0))
        return (result, try #require(backend.requests.withLock { $0.first }))
    }

    // MARK: Selection

    @Test func aValidBestTitleWinsOverALongerCandidate() async throws {
        let (result, _) = try await refine(#"{"candidates":["Harbor PostgreSQL Cutover Rollback Checklist","Harbor Rollout","Soak Test"],"best_title":"**Harbor Rollout Plan**"}"#)
        #expect(result.refinedTitle == "Harbor Rollout Plan", "sanitized, then honored")
        #expect(result.candidates.count == 3)
    }

    @Test(arguments: ["Weekly Sync", "", "Elena and Marco", "Harbor"])
    func anInvalidBestTitleFallsBackToTheCandidates(best: String) async throws {
        let (result, _) = try await refine(#"{"candidates":["Team Meeting","Harbor Rollout Plan","Update"],"best_title":"\#(best)"}"#)
        #expect(result.refinedTitle == "Harbor Rollout Plan")
    }

    @Test func candidateOnlyRepliesStillWork() async throws {
        #expect(try await refine(#"{"candidates":["Team Meeting","Harbor Rollout Plan","Update"]}"#).result.refinedTitle == "Harbor Rollout Plan")
        #expect(try await refine(#"["Team Meeting","Harbor Rollout Plan"]"#).result.refinedTitle == "Harbor Rollout Plan")
        #expect(try await refine("Here are titles:\n1. Team Meeting\n2. Harbor Rollout Plan").result.refinedTitle == "Harbor Rollout Plan")
    }

    @Test func aReplyWithOnlyABestTitleOrWithTextAroundItIsRead() async throws {
        #expect(try await refine(#"{"best_title":"Harbor Rollout Plan"}"#).result.refinedTitle == "Harbor Rollout Plan")
        #expect(try await refine(#"Sure: {"candidates":[],"best_title":"Harbor Rollout Plan"} Done."#).result.refinedTitle == "Harbor Rollout Plan")
    }

    @Test func aTruncatedOrGenericReplyKeepsTheDraft() async throws {
        let reply = #"{"candidates":["Harbor Rollout Plan"],"best_title":"Harbor Rollout Plan"}"#
        #expect(try await refine(reply, finishReason: "length", instant: "Solar panels").result.refinedTitle == "Solar panels")
        #expect(try await refine(reply, finishReason: "length").result.refinedTitle == nil)
        #expect(try await refine(#"{"candidates":["Update"],"best_title":"Weekly Sync"}"#, instant: "Solar panels").result.refinedTitle == "Solar panels")
    }

    // MARK: Prompt

    @Test func thePromptIsGroundedAndCarriesTheAnchorBesideTheSummary() async throws {
        let (_, request) = try await refine("{}")
        let system = request.messages[0].content, user = request.messages[1].content
        for rule in ["3 distinct candidate titles in English", "3-7 words", "<= 24 characters for CJK", "explicitly stated",
                     "Never invent names, dates or numbers", "only discussed", "main recurring topic", "Plain text only"] {
            #expect(system.contains(rule))
        }
        #expect(user == "Speakers: Elena, Marco\n\nSummary:\nThe rollout.\n\nTranscript excerpt (opening and closing):\nElena: The Harbor rollout.")
        let schema = try #require(request.responseFormat?.schemaJSON)
        let object = try #require(JSONSerialization.jsonObject(with: Data(schema.utf8)) as? [String: Any])
        #expect(object["required"] as? [String] == ["candidates", "best_title"])
    }

    @Test func withoutASummaryTheSketchIsTheEvidence() async throws {
        let (_, request) = try await refine("{}", summary: " \n", transcript: "Elena: We should review the Harbor rollout plan today.")
        #expect(request.messages[1].content.contains("Transcript sketch:\n"))
        #expect(!request.messages[1].content.contains("Summary:"))
    }

    @Test func aSmallContextTrimsTheAnchorAndTheSummaryAndNeverOverflows() async throws {
        let long = (0..<400).map { "Elena: Point \($0) of the Harbor rollout." }.joined(separator: "\n")
        let (_, request) = try await refine("{}", summary: long, transcript: long, ctxSize: 2600)
        let prompt = request.messages.map(\.content).joined()
        #expect(LocalLLMSummaryPrompt.estimateTokens(prompt) + request.maxTokens <= 2600)
        #expect(request.messages[1].content.contains("Transcript excerpt"))
        await #expect(throws: LocalLLMHarnessError.self) { try await refine("{}", ctxSize: 400) }
    }

    // MARK: Anchor

    @Test func aShortTranscriptIsTheWholeAnchorWithoutTimestamps() {
        #expect(LocalLLMTitleEngine.buildTitleAnchor(transcript: "[00:01] Elena:  Hi.\n\n[00:00:05] Marco: Bye.") == "Elena: Hi.\nMarco: Bye.")
        #expect(LocalLLMTitleEngine.buildTitleAnchor(transcript: "") == "")
        #expect(LocalLLMTitleEngine.buildTitleAnchor(transcript: "Hi.", maxScalars: 0) == "")
    }

    @Test(arguments: [60, 5000]) func aLongTranscriptGivesItsOpeningAndClosing(lines: Int) {
        let text = (0..<lines).map { "[00:01] Elena: line \($0) of the Harbor rollout" }.joined(separator: "\n")
        let anchor = LocalLLMTitleEngine.buildTitleAnchor(transcript: text)
        let parts = anchor.components(separatedBy: "\n[...]\n")
        #expect(anchor.unicodeScalars.count <= 1200 && anchor.unicodeScalars.count > 1000)
        #expect(parts.count == 2)
        #expect(parts[0].hasPrefix("Elena: line 0 of the Harbor rollout\nElena: line 1 "))
        #expect(parts[1].hasSuffix("Elena: line \(lines - 1) of the Harbor rollout"))
        #expect(Set(parts[0].split(separator: "\n")).isDisjoint(with: parts[1].split(separator: "\n")), "the ends never overlap")
    }

    @Test func oneEndlessLineIsCutAtWordsOnBothSides() {
        let anchor = LocalLLMTitleEngine.buildTitleAnchor(transcript: (0..<900).map { "word\($0)" }.joined(separator: " "))
        let parts = anchor.components(separatedBy: "\n[...]\n")
        #expect(anchor.unicodeScalars.count <= 1200)
        #expect(parts.count == 2 && parts[0].hasPrefix("word0 word1") && parts[0].hasSuffix("…"))
        #expect(parts[1].hasPrefix("…word") && parts[1].hasSuffix(" word899"))
        let unspaced = LocalLLMTitleEngine.buildTitleAnchor(transcript: String(repeating: "会議", count: 2000))
        #expect(unspaced.unicodeScalars.count <= 1200 && unspaced.unicodeScalars.count > 1000)
    }
}
