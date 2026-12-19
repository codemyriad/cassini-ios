import CryptoKit
import Foundation
import Synchronization
import Testing
import ZirmetoEngine

private final class StubLocalLLMBackend: LocalLLMBackend, @unchecked Sendable {
    let modelName: String
    private let state: Mutex<(responses: [LocalLLMCompletionResponse], requests: [LocalLLMCompletionRequest])>

    init(modelName: String = "stub-local-llm", responses: [LocalLLMCompletionResponse]) {
        self.modelName = modelName
        self.state = Mutex((responses, []))
    }

    var recordedRequests: [LocalLLMCompletionRequest] {
        state.withLock { $0.requests }
    }

    func complete(_ request: LocalLLMCompletionRequest) async throws -> LocalLLMCompletionResponse {
        state.withLock { box in
            box.requests.append(request)
            guard !box.responses.isEmpty else {
                return LocalLLMCompletionResponse(content: "", finishReason: "stop", model: modelName)
            }
            return box.responses.removeFirst()
        }
    }
}

private let validSummaryFixture = """
# Meeting Summary

## Overview

The team reviewed the Q3 PostgreSQL 16 migration plan and agreed to cut over on Tuesday after the load test passes.

## Key Points

- Elena confirmed staging replication lag stayed below 20 ms during peak synthetic load.
- Marco initially proposed migrating on Friday, then postponed it to Tuesday to avoid weekend on-call risk.

## Decisions

- Cut over production PostgreSQL to version 16 on Tuesday at 06:00 UTC instead of Friday.

## Action Items

- [ ] Elena - run the final 4-hour soak test on staging by Monday afternoon
- [ ] Marco - publish the rollback checklist in the ops runbook before Tuesday

## Open Questions

- Whether read-replica autoscaling needs a higher connection pool ceiling after cutover.

## Next Step

Elena will share the Monday soak-test metrics in the release channel before green-lighting Tuesday's cutover.
"""

@Suite struct LocalLLMTests {
    // MARK: - Vendored Contract SHA-256 Pin

    @Test func vendoredTierCatalogMatchesImmutableUpstreamPin() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }

        let pinData = try Data(contentsOf: root.appendingPathComponent("contracts/local-llm-tiers/UPSTREAM.json"))
        let pin = try #require(JSONSerialization.jsonObject(with: pinData) as? [String: String])
        let payload = try Data(contentsOf: root.appendingPathComponent("Packages/ZirmetoEngine/Sources/ZirmetoEngine/Resources/local-llm-tiers.json"))

        #expect(pin["repository"] == "https://github.com/codemyriad/cassini-ux")
        #expect(pin["path"] == "contract/local-llm-tiers.json")
        #expect(pin["commit"] == "0580ba50c494d456fe08fef958b29d1804621017")
        #expect(pin["commit"]?.count == 40)
        let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        #expect(pin["sha256"] == digest)

        let catalog = LocalLLMTierCatalog.bundled
        #expect(catalog.schemaVersion == "cassini-local-llm-tiers-v1")
        #expect(catalog.tiers.map(\.id) == ["quality", "balanced", "low-ram"])
        #expect(catalog.titleOnlyModel?.id == "qwen3.5-0.8b-q4_k_m")
        #expect(catalog.titleOnlyModel?.compressedBytes == 519_806_807)
        #expect(catalog.titleOnlyModel?.decodedBytes == 532_517_120)
        #expect(catalog.titleOnlyModel?.compressedSha256 == "9f4064917fca2efcf8741db875a9c0ff0920264200dbd8dbd27e3ff63df79a28")
        #expect(catalog.titleOnlyModel?.sourceSha256 == "bd258782e35f7f458f8aced1adc053e6e92e89bc735ba3be89d38a06121dc517")
    }

    // MARK: - 3-Tier Hardware-Adaptive Selector (Desktop & Mobile)

    @Test func desktopWorkstationSelectsTier3WithThinkingBudget() {
        let hw = LocalLLMHardwareProfile(
            platform: .desktop,
            totalRamGiB: 32.0,
            freeRamGiB: 16.0,
            vramGiB: nil,
            freeDiskGiB: 25.0
        )
        let sel = LocalLLMTierSelector.select(hardware: hw)
        #expect(sel.tierId == "quality")
        #expect(sel.rank == 3)
        #expect(sel.recommendedModelId == "gemma-4-26b-a4b-it-thinking-ud-iq2_m")
        #expect(sel.runtimeConfig?.kvCache == "q8_0")
        #expect(sel.runtimeConfig?.flashAttn == true)
        #expect(sel.runtimeConfig?.thinkingBudget == 1536)
        #expect(sel.runtimeConfig?.temperature == 0.0)
        #expect(sel.runtimeConfig?.effectiveMaxTokens(baseMaxTokens: 1600) == 3136)
        #expect(sel.runtimeConfig?.chatTemplateKwargs == ["enable_thinking": true])

        let flags = sel.runtimeConfig?.llamaFlags ?? []
        #expect(flags.contains("-ctk"))
        #expect(flags.contains("q8_0"))
        #expect(flags.contains("-ctv"))
        #expect(flags.contains("-fa"))
        #expect(flags.contains("on"))
        #expect(flags.contains("--reasoning"))
        #expect(flags.contains("--reasoning-budget"))
        #expect(flags.contains("1536"))
        #expect(flags.contains("--reasoning-format"))
        #expect(flags.contains("deepseek"))
    }

    @Test func desktopBalancedSelectsQ8OrF16BasedOnBackingMemory() {
        // 16 GB laptop with 8.5 GiB free RAM -> Tier 2 with q8_0 KV
        let midLaptop = LocalLLMHardwareProfile(
            platform: .desktop,
            totalRamGiB: 16.0,
            freeRamGiB: 8.5,
            vramGiB: nil,
            freeDiskGiB: 10.0
        )
        let selQ4 = LocalLLMTierSelector.select(hardware: midLaptop)
        #expect(selQ4.tierId == "balanced")
        #expect(selQ4.recommendedModelId == "gemma-4-e4b-it-q4_k_m")
        #expect(selQ4.runtimeConfig?.kvCache == "q4_0")
        #expect(selQ4.runtimeConfig?.thinkingBudget == 1024)
        #expect(selQ4.runtimeConfig?.chatTemplateKwargs == ["enable_thinking": true])
        #expect(selQ4.runtimeConfig?.llamaFlags.contains("--reasoning") == true)
        #expect(selQ4.runtimeConfig?.llamaFlags.contains("on") == true)

        // Laptop with 11.0 GiB free RAM -> Tier 2 keeps q4_0 KV (no current model promotes)
        let highLaptop = LocalLLMHardwareProfile(
            platform: .desktop,
            totalRamGiB: 16.0,
            freeRamGiB: 11.0,
            vramGiB: nil,
            freeDiskGiB: 10.0
        )
        let selHigh = LocalLLMTierSelector.select(hardware: highLaptop)
        #expect(selHigh.tierId == "balanced")
        #expect(selHigh.recommendedModelId == "gemma-4-e4b-it-q4_k_m")
        #expect(selHigh.runtimeConfig?.kvCache == "q4_0")
        #expect(selHigh.runtimeConfig?.llamaFlags.contains("-fa") == true)

        // 8 GB GPU (7.5 GiB free VRAM) with plentiful host RAM (12 GiB) -> GPU-backed stays q4_0!
        let gpu8GB = LocalLLMHardwareProfile(
            platform: .desktop,
            totalRamGiB: 32.0,
            freeRamGiB: 12.0,
            vramGiB: 7.5,
            freeDiskGiB: 10.0
        )
        let selGPU = LocalLLMTierSelector.select(hardware: gpu8GB)
        #expect(selGPU.tierId == "balanced")
        #expect(selGPU.recommendedModelId == "gemma-4-e4b-it-q4_k_m")
        #expect(selGPU.runtimeConfig?.kvCache == "q4_0")
    }

    @Test func lowRamAndLowDiskSafelyDowngradeOrDisable() {
        // Low-RAM 8 GB laptop -> Tier 1
        let lowRam = LocalLLMHardwareProfile(
            platform: .desktop,
            totalRamGiB: 8.0,
            freeRamGiB: 4.0,
            vramGiB: nil,
            freeDiskGiB: 5.0
        )
        let sel1 = LocalLLMTierSelector.select(hardware: lowRam)
        #expect(sel1.tierId == "low-ram")
        #expect(sel1.recommendedModelId == "gemma-4-e2b-it-iq4_xs")
        #expect(sel1.runtimeConfig?.kvCache == "q8_0")

        // Workstation RAM (16 GiB) but low disk (8 GiB < 12 GiB) -> downgrades to Tier 2
        let lowDiskForTier3 = LocalLLMHardwareProfile(
            platform: .desktop,
            totalRamGiB: 32.0,
            freeRamGiB: 16.0,
            vramGiB: nil,
            freeDiskGiB: 8.0
        )
        let selDowngraded = LocalLLMTierSelector.select(hardware: lowDiskForTier3)
        #expect(selDowngraded.tierId == "balanced")
        #expect(selDowngraded.downgradeReason == "insufficient_disk")

        // Below Tier 1 disk floor (2.0 GiB < 3.5 GiB) -> disabled
        let tinyDisk = LocalLLMHardwareProfile(
            platform: .desktop,
            totalRamGiB: 16.0,
            freeRamGiB: 10.0,
            vramGiB: nil,
            freeDiskGiB: 2.0
        )
        let selNone = LocalLLMTierSelector.select(hardware: tinyDisk)
        #expect(selNone.tierId == LocalLLMTierSelection.constrainedTierID)
        #expect(selNone.recommendedModelId == nil)
        #expect(selNone.isLocalLLMEnabled == false)

        // Unknown RAM -> unknown-ram sentinel (never invents a ratio)
        let unknown = LocalLLMHardwareProfile(
            platform: .desktop,
            totalRamGiB: 16.0,
            freeRamGiB: nil,
            vramGiB: nil,
            freeDiskGiB: 20.0
        )
        let selUnknown = LocalLLMTierSelector.select(hardware: unknown)
        #expect(selUnknown.tierId == LocalLLMTierSelection.unknownRamTierID)
        #expect(selUnknown.recommendedModelId == nil)
    }

    @Test func iOSAndIPadOSEnforceJetsamAndPlatformCaps() {
        // iPhone with sufficient Jetsam headroom -> Tier 1 (low-ram, q8_0)
        let iphone = LocalLLMHardwareProfile(
            platform: .iPhone,
            totalRamGiB: 8.0,
            freeRamGiB: 4.5,
            freeDiskGiB: 20.0,
            jetsamHeadroomGiB: 4.0
        )
        let selPhone = LocalLLMTierSelector.select(hardware: iphone)
        #expect(selPhone.tierId == "low-ram")
        #expect(selPhone.recommendedModelId == "gemma-4-e2b-it-iq4_xs")
        #expect(selPhone.runtimeConfig?.kvCache == "q8_0")

        // Even a hypothetical 16 GB iPhone stays capped at Tier 1 with q8_0 KV
        let hugePhone = LocalLLMHardwareProfile(
            platform: .iPhone,
            totalRamGiB: 16.0,
            freeRamGiB: 12.0,
            freeDiskGiB: 40.0,
            jetsamHeadroomGiB: 12.0
        )
        let selHugePhone = LocalLLMTierSelector.select(hardware: hugePhone)
        #expect(selHugePhone.tierId == "low-ram")
        #expect(selHugePhone.runtimeConfig?.kvCache == "q8_0")

        // iPhone with tight Jetsam headroom (2.5 GiB < 3.3 GiB peak RSS) -> disabled to avoid Jetsam kill
        let tightPhone = LocalLLMHardwareProfile(
            platform: .iPhone,
            totalRamGiB: 6.0,
            freeRamGiB: 4.0,
            freeDiskGiB: 20.0,
            jetsamHeadroomGiB: 2.5
        )
        let selTightPhone = LocalLLMTierSelector.select(hardware: tightPhone)
        #expect(selTightPhone.tierId == LocalLLMTierSelection.constrainedTierID)
        #expect(selTightPhone.recommendedModelId == nil)

        // iPad with 8 GB RAM (< 12 GB) -> capped at Tier 1
        let ipad8GB = LocalLLMHardwareProfile(
            platform: .iPad,
            totalRamGiB: 8.0,
            freeRamGiB: 8.0,
            freeDiskGiB: 20.0,
            jetsamHeadroomGiB: 8.0
        )
        #expect(LocalLLMTierSelector.select(hardware: ipad8GB).tierId == "low-ram")

        // iPad Pro with 16 GB RAM (>= 12 GB) and 8.5 GiB Jetsam headroom -> Tier 2 (balanced, q8_0)
        let ipad16GB = LocalLLMHardwareProfile(
            platform: .iPad,
            totalRamGiB: 16.0,
            freeRamGiB: 9.0,
            freeDiskGiB: 20.0,
            jetsamHeadroomGiB: 8.5
        )
        let selIPad = LocalLLMTierSelector.select(hardware: ipad16GB)
        #expect(selIPad.tierId == "balanced")
        #expect(selIPad.recommendedModelId == "gemma-4-e4b-it-q4_k_m")
        #expect(selIPad.runtimeConfig?.kvCache == "q4_0")

        // iPad Pro with 16 GB RAM and 15 GiB Jetsam headroom -> capped below Tier 3 (stays Tier 2, q4_0 KV)
        let ipadMax = LocalLLMHardwareProfile(
            platform: .iPad,
            totalRamGiB: 16.0,
            freeRamGiB: 15.0,
            freeDiskGiB: 40.0,
            jetsamHeadroomGiB: 15.0
        )
        let selIPadMax = LocalLLMTierSelector.select(hardware: ipadMax)
        #expect(selIPadMax.tierId == "balanced")
        #expect(selIPadMax.recommendedModelId == "gemma-4-e4b-it-q4_k_m")
        #expect(selIPadMax.runtimeConfig?.kvCache == "q4_0")

        // iPad Pro with 16 GB RAM but low Jetsam headroom (5.0 GiB < 7.3 GiB peak RSS) -> downgrades to Tier 1
        let ipadTight = LocalLLMHardwareProfile(
            platform: .iPad,
            totalRamGiB: 16.0,
            freeRamGiB: 10.0,
            freeDiskGiB: 20.0,
            jetsamHeadroomGiB: 5.0
        )
        #expect(LocalLLMTierSelector.select(hardware: ipadTight).tierId == "low-ram")
    }

    // MARK: - strict-v3 Prompt, Speaker Roster & Verifier

    @Test func strictV3PromptContainsTemplateRosterAndGroundingRules() throws {
        let transcript = """
        [00:00:05] Elena D'Angelo: Welcome everyone, let's discuss the PostgreSQL 16 migration and the staging soak test.
        [00:00:20] José García: I think we should move cutover from Friday to Tuesday so we avoid weekend risk.
        [00:00:35] Elena D'Angelo: Agreed, I will run the soak test on Monday.
        """
        let compiled = try LocalLLMSummaryPrompt.compileTranscript(transcript, ctxSize: 16384, maxOutputTokens: 1600)
        #expect(compiled.speakers == ["Elena D'Angelo", "José García"])
        #expect(compiled.language == "en")
        #expect(compiled.languageName == "English")
        #expect(compiled.compressed == false)

        let messages = LocalLLMSummaryPrompt.buildSummaryMessages(compiled: compiled)
        #expect(messages.count == 2)
        let system = messages[0].content
        #expect(system.contains("Template:"))
        for heading in LocalLLMSummaryPrompt.requiredHeadings {
            #expect(system.contains(heading))
        }
        #expect(system.contains("Elena D'Angelo, José García"))
        #expect(system.contains("Decisions & Reversals"))
        #expect(system.contains("Action Items"))
        #expect(system.contains("NEVER infer or invent tasks"))
    }

    @Test func verifierRejectsTemplatePlaceholdersAndTriggersSinglePassRepair() async throws {
        let echoedTemplate = """
        # Meeting Summary

        ## Overview

        One short paragraph covering the purpose of the meeting, the main outcome, and the current status.

        ## Key Points

        - Point 1
        - Point 2

        ## Decisions

        - Decision 1

        ## Action Items

        - [ ] Owner - action item, due date if known

        ## Open Questions

        None.

        ## Next Step

        None.
        """
        let ver = LocalLLMSummaryVerifier.verify(echoedTemplate)
        #expect(ver.ok == false)
        #expect(ver.echoedTemplatePlaceholders == true)
        #expect(ver.reasons.contains("template placeholders echoed"))

        let compiled = try LocalLLMSummaryPrompt.compileTranscript(
            "Elena: We agreed to migrate PostgreSQL on Tuesday and I will run the soak test on Monday.",
            ctxSize: 16384,
            maxOutputTokens: 1600
        )
        let backend = StubLocalLLMBackend(responses: [
            LocalLLMCompletionResponse(content: echoedTemplate, finishReason: "stop", promptTokens: 100, completionTokens: 80),
            LocalLLMCompletionResponse(content: validSummaryFixture, finishReason: "stop", promptTokens: 140, completionTokens: 110),
        ])
        let result = try await LocalLLMSummaryHarness.summarize(
            backend: backend,
            compiled: compiled,
            ctxSize: 16384,
            maxTokens: 1600,
            temperature: 0.0,
            thinkingBudget: 0
        )
        #expect(result.verification.ok == true)
        #expect(result.repaired == true)
        #expect(result.passes == 2)
        #expect(backend.recordedRequests.count == 2)
        #expect(backend.recordedRequests[0].temperature == 0.0)
        #expect(backend.recordedRequests[0].repeatPenalty == nil)
        #expect(backend.recordedRequests[0].chatTemplateKwargs == ["enable_thinking": false])
        #expect(backend.recordedRequests[1].repeatPenalty == nil)
    }

    @Test func verifierHappyPathUsesZeroOverheadSinglePassAndStripsReasoning() async throws {
        let wrapped = """
        <think>Let me organize the 7 headings carefully.</think>
        ```markdown
        \(validSummaryFixture)
        ```
        """
        let compiled = try LocalLLMSummaryPrompt.compileTranscript(
            "Elena: We agreed to migrate PostgreSQL on Tuesday and I will run the soak test on Monday.",
            ctxSize: 24576,
            maxOutputTokens: 2624
        )
        let backend = StubLocalLLMBackend(responses: [
            LocalLLMCompletionResponse(content: wrapped, finishReason: "stop", promptTokens: 120, completionTokens: 150),
        ])
        let result = try await LocalLLMSummaryHarness.summarize(
            backend: backend,
            compiled: compiled,
            ctxSize: 24576,
            maxTokens: 1600,
            temperature: 0.0,
            thinkingBudget: 1024
        )
        #expect(result.verification.ok == true)
        #expect(result.repaired == false)
        #expect(result.passes == 1)
        #expect(!result.summaryMarkdown.contains("<think>"))
        #expect(result.summaryMarkdown.hasPrefix("# Meeting Summary"))
        #expect(backend.recordedRequests.count == 1)
        #expect(backend.recordedRequests[0].maxTokens == 2624)
        #expect(backend.recordedRequests[0].thinkingBudget == 1024)
        #expect(backend.recordedRequests[0].chatTemplateKwargs == ["enable_thinking": true])
    }

    @Test func verifierDetectsRepetitionLoopAndAppliesRepairRepeatPenalty() async throws {
        let looped = """
        # Meeting Summary

        ## Overview

        We discussed the release schedule and deployment pipeline thoroughly.

        ## Key Points

        - We need to verify the database schema before deploying to production.
        - We need to verify the database schema before deploying to production.
        - We need to verify the database schema before deploying to production.
        - We need to verify the database schema before deploying to production.

        ## Decisions

        None.

        ## Action Items

        None.

        ## Open Questions

        None.

        ## Next Step

        None.
        """
        let ver = LocalLLMSummaryVerifier.verify(looped)
        #expect(ver.ok == false)
        #expect(ver.degenerateLoop != nil)

        let compiled = try LocalLLMSummaryPrompt.compileTranscript(
            "Elena: Verify the database schema before deploying to production.",
            ctxSize: 16384,
            maxOutputTokens: 1600
        )
        let backend = StubLocalLLMBackend(responses: [
            LocalLLMCompletionResponse(content: looped, finishReason: "stop"),
            LocalLLMCompletionResponse(content: validSummaryFixture, finishReason: "stop"),
        ])
        let result = try await LocalLLMSummaryHarness.summarize(
            backend: backend,
            compiled: compiled,
            ctxSize: 16384,
            maxTokens: 1600
        )
        #expect(result.repaired == true)
        #expect(result.passes == 2)
        #expect(backend.recordedRequests[1].repeatPenalty == 1.12)
    }

    // MARK: - 2-Stage Progressive Titles

    @Test func twoStageTitleEngineRejectsGenericFillersAndPreservesLanguage() async throws {
        // Anti-generic validation across EN, IT, FR, DE, CJK
        #expect(LocalLLMTitleEngine.validateCandidate("Weekly Sync").ok == false)
        #expect(LocalLLMTitleEngine.validateCandidate("Team Meeting Update").ok == false)
        #expect(LocalLLMTitleEngine.validateCandidate("Riunione settimanale").ok == false)
        #expect(LocalLLMTitleEngine.validateCandidate("Réunion d'équipe").ok == false)
        #expect(LocalLLMTitleEngine.validateCandidate("Wochenmeeting").ok == false)
        #expect(LocalLLMTitleEngine.validateCandidate("会議").ok == false)
        #expect(LocalLLMTitleEngine.validateCandidate("Elena Marco Sync", speakers: ["Elena", "Marco"]).ok == false)

        // Specific multilingual titles pass
        #expect(LocalLLMTitleEngine.validateCandidate("PostgreSQL 16 Production Cutover Plan").ok == true)
        #expect(LocalLLMTitleEngine.validateCandidate("Migrazione database PostgreSQL in produzione").ok == true)
        #expect(LocalLLMTitleEngine.validateCandidate("Q4請求書システム移行計画").ok == true)

        // Deterministic ranking picks highest-specificity candidate and strips weekday names
        let picked = LocalLLMTitleEngine.pickBestTitle(
            candidates: [
                "Weekly Team Sync",
                "PostgreSQL Cutover",
                "PostgreSQL 16 Tuesday Cutover and Soak Test",
            ],
            speakers: ["Elena", "Marco"]
        )
        #expect(picked == "PostgreSQL 16 Cutover and Soak Test")

        // End-to-end 2-stage pipeline with instant title callback
        let transcript = """
        [00:00:02] Elena: Today we are finalizing the PostgreSQL 16 cutover plan and staging soak test.
        [00:00:18] Marco: Let's move the production cutover from Friday to Tuesday at 06:00 UTC.
        [00:00:40] Elena: Great, I will run the 4-hour soak test on Monday and share the metrics.
        """
        let backend = StubLocalLLMBackend(modelName: "gemma-4-e2b", responses: [
            // Stage 1: instant title
            LocalLLMCompletionResponse(
                content: #"{"title_candidates":["PostgreSQL Migration Plan","Weekly Sync","Database Cutover Planning"],"best_title":"PostgreSQL Migration Plan"}"#
            ),
            // Summary pass
            LocalLLMCompletionResponse(content: validSummaryFixture),
            // Stage 2: refined 3-candidate JSON titles
            LocalLLMCompletionResponse(
                content: #"{"candidates":["Team Discussion","PostgreSQL 16 Tuesday Cutover Plan","PostgreSQL 16 Cutover and Soak Test"]}"#
            ),
        ])

        let capturedInstant = Mutex<String>("")
        let config = LocalLLMRuntimeConfig(ctxSize: 16384, kvCache: "q8_0", flashAttn: true, thinkingBudget: 0, temperature: 0.0)
        let pipeline = try await LocalLLMPipeline.run(
            backend: backend,
            transcript: transcript,
            config: config,
            runInstantTitle: true,
            onInstantTitle: { title in
                capturedInstant.withLock { $0 = title }
            }
        )

        #expect(capturedInstant.withLock { $0 } == "PostgreSQL Migration Plan")
        #expect(pipeline.instantTitle == "PostgreSQL Migration Plan")
        #expect(pipeline.refinedTitle == "PostgreSQL 16 Cutover and Soak Test")
        #expect(pipeline.titleCandidates.count == 3)
        #expect(pipeline.summary.verification.ok == true)
        #expect(pipeline.summary.passes == 1)
    }

    @Test func titleEngineFallsBackToInstantTitleOrNilNeverHardcodedEnglish() async throws {
        let compiled = try LocalLLMSummaryPrompt.compileTranscript(
            "Elena: Parliamo della migrazione del database PostgreSQL prevista per martedì prossimo con il team.",
            ctxSize: 16384,
            maxOutputTokens: 1600
        )
        let backend = StubLocalLLMBackend(responses: [
            LocalLLMCompletionResponse(content: #"{"candidates":["Riunione settimanale","Aggiornamento","Team Sync"]}"#),
        ])
        let withInstant = try await LocalLLMTitleEngine.generateTitles(
            backend: backend,
            compiled: compiled,
            summaryMarkdown: validSummaryFixture,
            ctxSize: 16384,
            precomputedInstant: (title: "Migrazione database PostgreSQL", elapsedMs: 120)
        )
        #expect(withInstant.refinedTitle == "Migrazione database PostgreSQL")

        let backend2 = StubLocalLLMBackend(responses: [
            LocalLLMCompletionResponse(content: #"{"candidates":["Weekly Sync","Team Meeting","Update"]}"#),
        ])
        let withoutInstant = try await LocalLLMTitleEngine.generateTitles(
            backend: backend2,
            compiled: compiled,
            summaryMarkdown: validSummaryFixture,
            ctxSize: 16384,
            runInstantTitle: false
        )
        #expect(withoutInstant.refinedTitle == nil)
    }

    // MARK: - Long-Input Linear Scaling (Bug Class #1, No Wall-Clock Sleep per D88)

    @Test func longTranscriptCompilationAndSketchStayBoundedAndLinear() throws {
        func syntheticTranscript(turns: Int) -> String {
            var lines: [String] = []
            lines.reserveCapacity(turns)
            for i in 0..<turns {
                let speaker = i.isMultiple(of: 2) ? "Elena" : "Marco"
                lines.append("[\(String(format: "%02d:%02d", (i / 60) % 60, i % 60))] \(speaker): Turn \(i) discusses PostgreSQL replication shard \(i % 17) and latency targets.")
            }
            return lines.joined(separator: "\n")
        }

        let big = syntheticTranscript(turns: 4000)
        let compiled = try LocalLLMSummaryPrompt.compileTranscript(big, ctxSize: 16384, maxOutputTokens: 1600)
        #expect(compiled.speakers == ["Elena", "Marco"])
        #expect(compiled.compressed == true)
        #expect(compiled.estimatedTokens <= 16384 - 1600)

        let sketch = LocalLLMTitleEngine.buildTitleSketch(transcript: big, maxTokens: 750)
        #expect(!sketch.isEmpty)
        #expect(sketch.contains("Speakers:"))
        #expect(sketch.contains("Opening:"))
    }

    // MARK: - Decision-Preserving Compression Regressions

    @Test func longTranscriptCompressionRetainsOpeningProposalAndMiddleCancellation() throws {
        var lines: [String] = []
        lines.append("[00:00:05] Elena: We agreed to delete the legacy analytics database on Friday.")
        lines.append("[00:00:12] Marco: Yes")
        for i in 0..<260 {
            let speaker = i.isMultiple(of: 2) ? "Elena" : "Marco"
            lines.append("[\(String(format: "%02d:%02d", (i / 60) % 60, i % 60))] \(speaker): We reviewed telemetry dashboards and cache hit graphs for region alpha during segment \(i).")
        }
        lines.append("[00:45:12] Marco: Actually we must cancel the database deletion and keep the legacy analytics database online.")
        lines.append("[00:45:19] Elena: Agreed")
        for i in 260..<520 {
            let speaker = i.isMultiple(of: 2) ? "Elena" : "Marco"
            lines.append("[\(String(format: "%02d:%02d", (i / 60) % 60, i % 60))] \(speaker): We also looked at dashboard color palettes and chart layouts for reporting view \(i).")
        }
        lines.append("[01:25:00] Elena: Thanks everyone, goodbye.")

        let transcript = lines.joined(separator: "\n")
        // Tier 1 context size (16384) with 1600 output tokens forces compression.
        let compiled = try LocalLLMSummaryPrompt.compileTranscript(
            transcript,
            ctxSize: 16384,
            maxOutputTokens: 1600
        )
        #expect(compiled.compressed == true)
        #expect(compiled.estimatedTokens <= 16384 - 1600)
        #expect(compiled.text.contains("delete the legacy analytics database"))
        #expect(compiled.text.contains("cancel the database deletion"))
        #expect(compiled.text.contains("keep the legacy analytics database online"))
    }

    @Test func compressionFailsExplicitlyWhenProtectedContentCannotFitOrLanguageUnsupported() throws {
        // Every turn is protected (contains a decision/cancellation); tight budget cannot fit them all.
        var protectedLines: [String] = []
        for i in 0..<80 {
            let speaker = i.isMultiple(of: 2) ? "Elena" : "Marco"
            protectedLines.append("[00:\(String(format: "%02d", i % 60)):00] \(speaker): We decided to approve release milestone \(i) and cancel rollback step \(i) by Friday.")
        }
        let denseDecisions = protectedLines.joined(separator: "\n")
        #expect(throws: LocalLLMHarnessError.self) {
            _ = try LocalLLMSummaryPrompt.compileTranscript(
                denseDecisions,
                ctxSize: 4096,
                maxOutputTokens: 1000
            )
        }

        // Overflowing French transcript must fail explicitly rather than silently dropping decisions.
        var frenchLines: [String] = []
        for i in 0..<250 {
            let speaker = i.isMultiple(of: 2) ? "Claire" : "Lucas"
            frenchLines.append("[\(String(format: "%02d:%02d", (i / 60) % 60, i % 60))] \(speaker): Nous avons décidé avec cette équipe de revoir les plans pour la migration numéro \(i) dans notre projet.")
        }
        let longFrench = frenchLines.joined(separator: "\n")
        #expect(throws: LocalLLMHarnessError.self) {
            _ = try LocalLLMSummaryPrompt.compileTranscript(
                longFrench,
                ctxSize: 8192,
                maxOutputTokens: 1600
            )
        }
    }

    // MARK: - Japanese & Chinese Title Sketch Regressions

    @Test func japaneseAndChineseTitleSketchesRetainConcreteTopicAndClipCleanly() {
        let japaneseLabeled = """
        田中: 来週の請求書システム移行計画とスケジュールを確認しましょう。
        佐藤: ステージング環境での負荷テストは月曜日に完了する予定です。
        田中: 決済ゲートウェイのタイムアウト設定とロールバック手順もレビューしておきます。
        佐藤: ありがとうございます、火曜日の朝六時に本番切り替えを実施します。
        """
        let jaSketch = LocalLLMTitleEngine.buildTitleSketch(transcript: japaneseLabeled, maxTokens: 750)
        #expect(jaSketch.contains("Speakers: 田中, 佐藤"))
        #expect(jaSketch.contains("Opening:"))
        #expect(jaSketch.contains("請求書システム移行"))
        #expect(jaSketch != "Speakers: 田中, 佐藤")

        // Long unspaced Chinese turns that exceed per-turn budget must be clipped, not discarded.
        let chineseLabeled = """
        王伟: 今天我们重点讨论下周核心数据库从旧集群迁移到新分片架构的详细实施方案以及灰度发布窗口与回滚预案和压测指标验证流程确保零停机完成切换。
        李娜: 好的，压测报告显示新分片集群在高并发读写场景下延迟稳定在二十毫秒以内，我们可以按计划在周二凌晨执行正式切换并同步通知运维团队值守。
        """
        let zhSketch = LocalLLMTitleEngine.buildTitleSketch(transcript: chineseLabeled, maxTokens: 750)
        #expect(zhSketch.contains("Speakers: 王伟, 李娜"))
        #expect(zhSketch.contains("Opening:"))
        #expect(zhSketch.contains("数据库"))
        #expect(zhSketch != "Speakers: 王伟, 李娜")

        // Unlabeled Japanese and Chinese input must still produce a non-empty topical sketch.
        let japaneseUnlabeled = "来週の請求書システム移行計画と本番切り替え手順について確認しました。"
        let jaUnlabeledSketch = LocalLLMTitleEngine.buildTitleSketch(transcript: japaneseUnlabeled, maxTokens: 750)
        #expect(!jaUnlabeledSketch.isEmpty)
        #expect(jaUnlabeledSketch.contains("請求書システム移行"))

        let chineseUnlabeled = "本次讨论确认了下周数据库迁移方案和回滚演练时间安排。"
        let zhUnlabeledSketch = LocalLLMTitleEngine.buildTitleSketch(transcript: chineseUnlabeled, maxTokens: 750)
        #expect(!zhUnlabeledSketch.isEmpty)
        #expect(zhUnlabeledSketch.contains("数据库迁移"))
    }

    @Test func instantTitleSkipsGenerationWhenNoSourceContentSurvives() async throws {
        // Labeled filler-only transcript: no substantive turn survives -> sketch must be empty, 0 LLM calls.
        let fillerLabeled = """
        Alice: Hi
        Bob: Hello
        Alice: Ok
        """
        #expect(LocalLLMTitleEngine.buildTitleSketch(transcript: fillerLabeled).isEmpty)

        let compiled = try LocalLLMSummaryPrompt.compileTranscript(fillerLabeled, ctxSize: 16384, maxOutputTokens: 1600)
        let backend = StubLocalLLMBackend(responses: [
            LocalLLMCompletionResponse(
                content: #"{"title_candidates":["Invented Quarterly Roadmap"],"best_title":"Invented Quarterly Roadmap"}"#
            ),
        ])
        let stage1 = try await LocalLLMTitleEngine.generateInstantTitle(
            backend: backend,
            compiled: compiled,
            ctxSize: 16384
        )
        #expect(stage1.title.isEmpty)
        #expect(stage1.elapsedMs == 0)
        #expect(backend.recordedRequests.isEmpty)

        // Unlabeled empty/trivial transcript also skips Stage 1 without calling backend.
        let compiledEmpty = try LocalLLMSummaryPrompt.compileTranscript("uh\nhmm", ctxSize: 16384, maxOutputTokens: 1600)
        let stage1Empty = try await LocalLLMTitleEngine.generateInstantTitle(
            backend: backend,
            compiled: compiledEmpty,
            ctxSize: 16384
        )
        #expect(stage1Empty.title.isEmpty)
        #expect(backend.recordedRequests.isEmpty)
    }

    // MARK: - Standalone Title Refinement (`title-v2-standalone`, D-1530)

    @Test func standaloneTitleRequestUsesTextOnlyThinkingOffAndUntrustedDataFields() async throws {
        let input = StandaloneTitleInput(
            draft: "Harbor rollout",
            language: "en-US",
            evidence: "We should review the Harbor rollout plan.\nThe Harbor rollout starts with battery suppliers."
        )
        let backend = StubLocalLLMBackend(modelName: "qwen3.5-0.8b-q4_k_m", responses: [
            LocalLLMCompletionResponse(content: "Harbor Rollout Plan", finishReason: "stop", model: "qwen3.5-0.8b-q4_k_m"),
        ])

        let title = try await LocalLLMTitleEngine.generateStandaloneTitle(
            backend: backend,
            input: input,
            speakers: ["Elena"],
            ctxSize: 4096
        )
        #expect(title == "Harbor Rollout Plan")
        #expect(backend.recordedRequests.count == 1)
        let req = try #require(backend.recordedRequests.first)
        #expect(req.messages.count == 2)
        #expect(req.messages[0].role == .system)
        #expect(req.messages[0].content == LocalLLMTitleEngine.standaloneTitleSystemPrompt)
        #expect(req.messages[1].role == .user)
        #expect(req.messages[1].content.contains("draft: Harbor rollout"))
        #expect(req.messages[1].content.contains("language: en-US"))
        #expect(req.messages[1].content.contains("We should review the Harbor rollout plan."))
        #expect(req.thinkingBudget == 0)
        #expect(req.chatTemplateKwargs == ["enable_thinking": false])
        #expect(req.responseFormat == nil)
        #expect(req.temperature == 0.0)
    }

    @Test func standaloneValidationRejectsInvalidThinkingRefusalTruncatedWrongLanguageGenericAndUngroundedOutputs() {
        let input = StandaloneTitleInput(
            draft: "Harbor rollout",
            language: "en-US",
            evidence: "We reviewed the Harbor rollout plan and battery suppliers."
        )

        // Truncated
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Harbor Rollout Plan", input: input, finishReason: "length") == nil)
        // Multiline
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Harbor Rollout Plan\nSelected from evidence.", input: input) == nil)
        // Thinking tags & plain thinking preambles (rejected before cleanup)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("<think>checking draft</think> Harbor Rollout Plan", input: input) == nil)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("<thought>draft</thought> Harbor Rollout Plan", input: input) == nil)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("[Start thinking] draft [End thinking] Harbor Rollout Plan", input: input) == nil)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Thinking Process: Harbor Rollout Plan", input: input) == nil)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Reasoning: Harbor Rollout Plan", input: input) == nil)
        // Refusals
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Sorry, I cannot title the Harbor rollout", input: input) == nil)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("As an AI, Harbor rollout plan", input: input) == nil)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Mi dispiace, non posso creare un titolo", input: input) == nil)
        // Invalid JSON / code fence wrappers
        #expect(LocalLLMTitleEngine.validateStandaloneTitle(#"{"best_title":"Harbor Rollout Plan"}"#, input: input) == nil)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("```Harbor Rollout Plan```", input: input) == nil)
        // Wrong language
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Harbor rollout della battery", input: input) == nil)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("データベース移行計画", input: input) == nil)
        // Generic / speaker-only
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Weekly Sync", input: input) == nil)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Elena Sync", input: input, speakers: ["Elena"]) == nil)
        // Word count outside 2-6 words (Stage 1 tokenization)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Harbor", input: input) == nil)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Harbor rollout plan and battery suppliers review", input: input) == nil)
        // Ungrounded word not in draft or evidence
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Harbor Rollout Budget", input: input) == nil)
        // Grounded in evidence, but shares no non-stop word with draft
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Battery Suppliers Plan", input: input) == nil)
        // Valid grounded title passes
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Harbor Rollout Battery Plan", input: input) == "Harbor Rollout Battery Plan")
    }

    @Test func standaloneValidationHandlesAccentsDecomposedInputItalianWrongLanguageAndLiteralAI() {
        let italianInput = StandaloneTitleInput(
            draft: "qualità acqua",
            language: "it-IT",
            evidence: "Piano per la qualità dell’acqua e energia solare."
        )
        // NFD output matches NFC draft/evidence and normalizes to NFC.
        #expect(
            LocalLLMTitleEngine.validateStandaloneTitle("Piano qualita\u{300} dell’acqua", input: italianInput)
                == "Piano qualità dell’acqua"
        )
        // Opposite-language English stop word rejected on Italian transcript.
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("The qualità acqua", input: italianInput) == nil)

        // Literal "AI" counts as content when present in draft/evidence.
        let aiInput = StandaloneTitleInput(
            draft: "AI safety",
            language: "en-US",
            evidence: "We reviewed AI safety testing for the rollout."
        )
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("AI Safety Testing", input: aiInput) == "AI Safety Testing")

        // Lowercase Italian preposition "ai" is a stop word, not literal "AI" content.
        let italianPrepInput = StandaloneTitleInput(
            draft: "energia solare",
            language: "it-IT",
            evidence: "Parliamo ai clienti di energia solare."
        )
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("AI energia solare", input: italianPrepInput) == nil)

        // Literal "AI" stays content even when lowercase "ai" also appears as Italian filler in evidence.
        let mixedAIInput = StandaloneTitleInput(
            draft: "sicurezza AI",
            language: "it-IT",
            evidence: "Spieghiamo ai clienti la sicurezza AI e la sicurezza AI."
        )
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Sicurezza AI clienti", input: mixedAIInput) == "Sicurezza AI clienti")
        // Literal "AI" in English evidence does not authorize lowercase Italian preposition "ai".
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("ai Safety Testing", input: aiInput) == nil)
    }

    @Test func standaloneValidationRejectsRawMalformedOutputInventedNumbersDecisionsAndAmbiguousUndFiller() {
        let atlas = StandaloneTitleInput(
            draft: "Atlas Rollout",
            language: "und",
            evidence: "the Atlas Rollout and the Atlas Rollout"
        )

        // Raw malformed checks before sanitize: non-stop finishReason, leading/trailing/internal newlines, ellipses.
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Atlas Rollout", input: atlas, finishReason: "length") == nil)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Atlas Rollout", input: atlas, finishReason: "error") == nil)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Atlas Rollout", input: atlas, finishReason: "") == nil)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("\nAtlas Rollout", input: atlas) == nil)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Atlas Rollout\n", input: atlas) == nil)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Atlas\nRollout", input: atlas) == nil)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Atlas Rollout\u{2026}", input: atlas) == nil)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Atlas Rollout...", input: atlas) == nil)

        // Ungrounded numbers and stop-list negatives / EN+IT decision words are rejected.
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Atlas Rollout 9999", input: atlas) == nil)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Atlas Rollout Approved", input: atlas) == nil)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Atlas Rollout cancelled", input: atlas) == nil)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Not Atlas Rollout", input: atlas) == nil)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Non Atlas Rollout", input: atlas) == nil)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Atlas Rollout Approvato", input: atlas) == nil)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Atlas Rollout Rifiutato", input: atlas) == nil)

        // Short `und` evidence with EN filler rejects opposite-language IT filler even when detectLanguage is nil.
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Il Atlas Rollout", input: atlas) == nil)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("The Atlas Rollout", input: atlas) == "The Atlas Rollout")

        // Truly ambiguous `und` evidence rejects unsupported exclusive filler from either language.
        let ambiguousUnd = StandaloneTitleInput(
            draft: "Atlas Rollout",
            language: "und",
            evidence: "in Atlas Rollout in Atlas Rollout"
        )
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Il Atlas Rollout", input: ambiguousUnd) == nil)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("The Atlas Rollout", input: ambiguousUnd) == nil)
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Atlas Rollout", input: ambiguousUnd) == "Atlas Rollout")

        // Legitimate grounded numbers and grounded decision words still pass.
        let grounded = StandaloneTitleInput(
            draft: "Atlas Rollout",
            language: "en-US",
            evidence: "We approved the Atlas Rollout 16 and reviewed Atlas Rollout 16."
        )
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Atlas Rollout 16", input: grounded) == "Atlas Rollout 16")
        #expect(LocalLLMTitleEngine.validateStandaloneTitle("Atlas Rollout Approved", input: grounded) == "Atlas Rollout Approved")
    }
}
