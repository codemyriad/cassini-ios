# D-1318 residual audit

[Implementation PR 227](https://github.com/codemyriad/cassini-ios/pull/227) · [Shared PR 130](https://github.com/codemyriad/cassini-ux/pull/130)

Run `git ls-files | grep -i cassini` (zero paths) and `git grep -inI cassini`.
This file is itself migration documentation. Its own matches are the commands,
links and literal handoff references here. Retire this report after the manual
repository switch and transfer any remaining exceptions to the release audit.

## How to read the inventory

Every matching line outside this report is listed below, including all occurrences on
that line. Codes give the reason and removal condition. Silvio owns the iOS changes.

* **R** covers live repository names, sibling checkouts, source credits, links, exact CI conditions, test expectations and pin receipts. Switch each only after Silvio moves that repository and verifies its consumers.
* **V** identifies the existing recorder repository, viewer paths and fixture provenance. Keep the historical source for reproducibility until the owner publishes replacement vectors. No recorder repository change is part of this PR.
* **B** identifies published sherpa-onnx tags, binary URLs and notices. Move only with a replacement release and verified checksums.
* **D** covers the deferred distribution host, D54 request identity, notices, allowlist and negative redirect tests. Change together after Chris mirrors and validates models, notices, redirects, ranges and hashes.
* **M** identifies archived model manifests, including descriptions of other clients. Replace only with new pinned host snapshots when the corresponding compatibility tests retire.
* **T** covers the legacy Opus namespace and its encode, strip, read and corruption tests. Change the write selector after all supported readers and writers pass D124 and Chris coordinates the switch. Keep parsing and tests for archived recordings.
* **F** covers portable v1 schema, MIME, digest domain, status vocabulary, published fixture fields, reader tool paths, transcript format and private extension keys. Preserve while v1 archives or their conformance suite are supported.
* **U** covers upstream v5 lookup IDs, generator mappings, immutable token and catalog provenance, policy schemas and shared vector formats. Update only with versioned replacements and regenerated receipts. The independent model-tier policy stays at its existing pin to avoid changing model selection.
* **H** resolves files in the frozen palette baseline at f437a999d48b5489093e7d6b8326e32d7a00b69a. Remove when that historical comparison retires.

## Manual repository handoff

For each mapping below update the exact `https://github.com/codemyriad/<name>` URL,
git origin with `.git`, API slug, checks and sibling paths in the R rows. Preserve
commit IDs and historical link suffixes. Verify checkout, repository guards, CI,
webhooks, screenshot refresh hashes and external worker clones before retiring any reference.

| Current repository | After manual move | Consumers |
|---|---|---|
| codemyriad/cassini-ios | codemyriad/zirmeto-ios | origin, app source link, CI, simulator-gate, screenshots, daily-testflight, release API, screenshot-refresh/apps.json |
| codemyriad/cassini-format | codemyriad/zirmeto-format | actions/checkout@v7 in ci.yml, simulator-gate.yml and screenshots.yml at 32f37a6200c88bdd4d23c1f44497f1761f3401da, sibling checkout, conformance, schema and Python reader |
| codemyriad/cassini-ux | codemyriad/zirmeto-ux | brand fetch, UPSTREAM.json receipts, generators, tests and screenshot utilities, shared revision e4808a183ad8fa726d0002183a73678c8fe73a67, model tiers 60778129f138a148c622dc8569ca57b2a0ff8f00 |
| codemyriad/cassini-android | codemyriad/zirmeto-android | rebuild branch, comparison docs, runtime parity and screenshot refresh |
| codemyriad/cassini-mac | codemyriad/zirmeto-mac | screenshot refresh and platform references |
| codemyriad/cassini-gnome | codemyriad/zirmeto-gnome | screenshot refresh |
| codemyriad/cassini-summary-llm | codemyriad/zirmeto-summary-llm | title model source receipts |

No workflow calls an action hosted by a moving repository. Keep both binary targets in
`Package.swift` and `scripts/native-dependencies.json` at
`https://github.com/codemyriad/sherpa-onnx/releases/download/v1.13.7-cassini-mobile.1/`
with files `sherpa-onnx-1.13.7-0c2ee3f-ios.2-no-tts.xcframework.zip` and
`onnxruntime-ios-static-xcframework-1.27.1.xcframework.zip`. These URLs are independent of the moves.

## Verification

The PR links the tested head and job results. Use the shared round-trip verify.py,
RecordingIdentityTests, ConformanceTests, CrossAppVectorTests, AppStoreManifestTests,
scripts/check-strings.sh, generator checks, test-daily-testflight.py, test-testflight-archive.py,
the package build and simulator gate. Verify the signed app, activity, App Group and
TestFlight record separately with Chris. Registration and release are outside this change.

## Matching lines

749 lines across 196 files.

| Path | Reason and lines |
|---|---|
| `.github/screenshot-refresh/apps.json` | R 7, 29, 47, 64 |
| `.github/workflows/ci.yml` | R 1, 112, 115, 178, 180 |
| `.github/workflows/daily-testflight.yml` | R 14 |
| `.github/workflows/screenshot-refresh.yml` | R 1, 2 |
| `.github/workflows/screenshots.yml` | R 27, 45, 48 |
| `.github/workflows/simulator-gate.yml` | R 81, 113, 116 |
| `.gitignore` | R 16 |
| `AGENTS.md` | V 3 |
| `Package.swift` | B 5, 17, 18 |
| `Packages/ZirmetoCohere/Tests/ZirmetoCohereTests/CohereTests.swift` | D 143 |
| `Packages/ZirmetoEngine/Sources/ZirmetoEngine/LocalLLM/LocalLLMTierCatalog.swift` | R 3 |
| `Packages/ZirmetoEngine/Sources/ZirmetoEngine/LocalLLM/LocalLLMTitleEngine.swift` | R 62 |
| `Packages/ZirmetoEngine/Sources/ZirmetoEngine/LocalLLM/LocalLLMTranscriptCompressor.swift` | R 4 |
| `Packages/ZirmetoEngine/Sources/ZirmetoEngine/Models/ModelCatalog.swift` | D 134, 146 · V 256 |
| `Packages/ZirmetoEngine/Sources/ZirmetoEngine/Models/ModelUserAgent.swift` | D 3, 4, 10 |
| `Packages/ZirmetoEngine/Sources/ZirmetoEngine/Resources/import-types.json` | U 2, 5 |
| `Packages/ZirmetoEngine/Sources/ZirmetoEngine/Resources/local-llm-tiers.json` | U 2 |
| `Packages/ZirmetoEngine/Sources/ZirmetoEngine/Settings/Licenses.swift` | R 30 |
| `Packages/ZirmetoEngine/Sources/ZirmetoEngine/Titles/AppleTitleRefiner.swift` | R 171 |
| `Packages/ZirmetoEngine/Sources/ZirmetoEngine/Titles/TitleRefinementModel.swift` | R 19 |
| `Packages/ZirmetoEngine/Tests/ZirmetoEngineTests/CrossAppVectorTests.swift` | R 11, 235, 248 · F 247, 250, 256 |
| `Packages/ZirmetoEngine/Tests/ZirmetoEngineTests/ExportServiceTests.swift` | T 130 |
| `Packages/ZirmetoEngine/Tests/ZirmetoEngineTests/ImportPolicyTests.swift` | R 14 |
| `Packages/ZirmetoEngine/Tests/ZirmetoEngineTests/ImportServiceTests.swift` | F 42, 44, 819, 835 · V 52, 56 · T 67, 256, 289, 470, 705, 709, 752 |
| `Packages/ZirmetoEngine/Tests/ZirmetoEngineTests/LanguageTagVectorTests.swift` | V 174 · T 277, 287 |
| `Packages/ZirmetoEngine/Tests/ZirmetoEngineTests/LicensesModelTests.swift` | R 48 · D 79, 80 |
| `Packages/ZirmetoEngine/Tests/ZirmetoEngineTests/LocalLLMTests.swift` | R 72 · U 80 |
| `Packages/ZirmetoEngine/Tests/ZirmetoEngineTests/MarkdownServiceTests.swift` | F 30, 163 · T 134 |
| `Packages/ZirmetoEngine/Tests/ZirmetoEngineTests/Models/ArtifactFetcherCompletionTests.swift` | D 10 |
| `Packages/ZirmetoEngine/Tests/ZirmetoEngineTests/Models/ArtifactFetcherTests.swift` | D 376, 382 |
| `Packages/ZirmetoEngine/Tests/ZirmetoEngineTests/Models/DistManifestTests.swift` | D 65, 120, 162, 164 |
| `Packages/ZirmetoEngine/Tests/ZirmetoEngineTests/Models/ModelCatalogTests.swift` | D 125, 129, 130, 131, 185 |
| `Packages/ZirmetoEngine/Tests/ZirmetoEngineTests/Models/ModelInstallerTests.swift` | D 165, 174 |
| `Packages/ZirmetoEngine/Tests/ZirmetoEngineTests/Models/ModelUserAgentTests.swift` | D 9, 22 |
| `Packages/ZirmetoEngine/Tests/ZirmetoEngineTests/Models/NetworkModelFetcherTests.swift` | D 142 |
| `Packages/ZirmetoEngine/Tests/ZirmetoEngineTests/Models/RedirectPolicyTests.swift` | D 8, 26, 28, 34, 55, 56, 57, 76, 77, 89, 90, 95, 96 |
| `Packages/ZirmetoEngine/Tests/ZirmetoEngineTests/Resources/cross-app-vectors/expected.json` | F 6, 32 |
| `Packages/ZirmetoEngine/Tests/ZirmetoEngineTests/Resources/model-host/manifest-2026-10-27.json` | M 4, 184, 199, 214, 244, 319, 337, 355, 373, 391, 409, 427, 445, 463, 481, 499, 517, 535, 553, 571, 589, 607, 625, 643, 661, 679, 697, 715, 733, 751, 769, 787, 805, 823, 841, 859, 877, 895, 913, 931 |
| `Packages/ZirmetoEngine/Tests/ZirmetoEngineTests/Resources/model-host/manifest-2026-11-10.json` | M 4, 214, 229, 244, 274, 349, 367, 385, 403, 421, 439, 457, 475, 493, 511, 529, 547, 565, 583, 601, 619, 637, 655, 673, 691, 709, 727, 745, 763, 781, 799, 817, 835, 853, 871, 889, 907, 925, 943, 961, 979 |
| `Packages/ZirmetoEngine/Tests/ZirmetoEngineTests/Resources/model-host/manifest-2026-12-01.json` | M 4, 279, 294, 309, 339, 369, 399, 469, 484, 499, 524, 542, 560, 578, 596, 614, 632, 650, 668, 686, 704, 722, 740, 758, 776, 794, 812, 830, 848, 866, 884, 902, 920, 938, 956, 974, 992, 1010, 1028, 1046, 1064, 1082, 1100, 1118, 1136, 1154, 1172, 1190, 1208, 1226, 1244, 1262, 1280, 1298, 1316, 1334, 1352 |
| `Packages/ZirmetoInference/Tests/ZirmetoInferenceTests/LicenseAssetsTests.swift` | B 78, 79 · D 96 |
| `Packages/ZirmetoInference/Tests/ZirmetoInferenceTests/ModelUserAgentLoopbackTests.swift` | D 13 |
| `Packages/ZirmetoInference/Tests/ZirmetoInferenceTests/URLSessionTransportTests.swift` | D 16, 29, 34, 38, 47, 61, 69, 90, 103, 111 |
| `Packages/ZirmetoNotebook/Sources/ZirmetoNotebook/Export/MarkdownExport.swift` | F 118 |
| `Packages/ZirmetoNotebook/Sources/ZirmetoNotebook/Model/RecurringTopicTitle.swift` | R 3, 9 |
| `Packages/ZirmetoNotebook/Sources/ZirmetoNotebook/Portable/PortableTranscript.swift` | F 8 |
| `Packages/ZirmetoNotebook/Sources/ZirmetoNotebook/Search/SemanticPassageChunker.swift` | F 3 |
| `Packages/ZirmetoNotebook/Sources/ZirmetoNotebook/Transcript/TurnModel.swift` | V 3 |
| `Packages/ZirmetoNotebook/Sources/ZirmetoNotebook/Transcription/ParakeetDecode.swift` | V 5 |
| `Packages/ZirmetoNotebook/Sources/ZirmetoNotebook/Transcription/SpeechFeed.swift` | V 4 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/CohereFinalPolicyTests.swift` | R 27 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Export/MarkdownExportTests.swift` | F 105 · R 135 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/HeadStartVectorTests.swift` | R 6 · U 30, 59 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/LegacyRecordingTimeTests.swift` | T 50, 78 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/LongRunMeasurementTests.swift` | T 62 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/ManifestSchema.swift` | R 6, 25 · F 12 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/NoteRepositoryMeetingTimeTests.swift` | T 151, 152, 153 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/PortableFixtures.swift` | F 27, 28 · T 48 · R 63, 65 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/PortableTranscriptTests.swift` | T 94, 109, 524 · F 653, 654, 668, 843 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/ProvenanceGoldenTests.swift` | R 140 · F 145 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/RecordedMeetingReaderParityTests.swift` | R 8, 243 · F 11 · T 110, 147, 150 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/RecordedMeetingTimeTests.swift` | T 111 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/RecurringTopicTitleTests.swift` | R 6 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/export/UPSTREAM.json` | R 2 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/export/export-vectors.json` | V 4 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/head-start/UPSTREAM.json` | R 2 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/head-start/mobile-prefix-checkpoint-vectors.json` | U 2, 75, 754 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/head-start/transcription-mode-vectors.json` | U 2 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/interjections/README.md` | V 5, 11, 12, 30, 31, 33, 44 · U 7, 39, 43 · R 25 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/interjections/acknowledgment.expected.json` | U 2 · V 4 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/interjections/acknowledgment.words.json` | U 2 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/interjections/brief-reply.expected.json` | U 2 · V 4 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/interjections/brief-reply.words.json` | U 2 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/interjections/competing.expected.json` | U 2 · V 4 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/interjections/competing.words.json` | U 2 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/interjections/generate.ts` | V 2, 23, 31, 153 · U 11, 102, 152 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/interjections/make_fixtures.py` | U 2, 58 · R 69 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/interjections/monologue.expected.json` | U 2 · V 4 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/interjections/monologue.words.json` | U 2 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/interjections/overlapping-turns.expected.json` | U 2 · V 4 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/interjections/overlapping-turns.words.json` | U 2 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/interjections/seam-gap.expected.json` | U 2 · V 4 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/interjections/seam-gap.words.json` | U 2 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/markdown/UPSTREAM.json` | R 2 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/marked-moments/UPSTREAM.json` | R 2 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/marked-moments/marked-moments-passthrough.expected.json` | F 42, 98 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/marked-moments/marked-moments.expected.json` | F 13, 54, 75 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/marked-moments/marked-moments.md` | F 20 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/semantic-search/UPSTREAM.json` | R 2 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/status-badges/UPSTREAM.json` | R 2 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/status-badges/brand/tokens.json` | U 2, 4 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/status-badges/contract/LIBRARY-RULES.md` | R 61, 69 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/status-badges/contract/STATUS-BADGES.md` | R 69 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/status-badges/strings/strings.json` | U 2514, 2528, 2549, 4482, 4707, 22628, 22671, 29001, 29035, 35013, 35759, 35773 · D 4197 · V 19883 · R 35571 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/status-badges/vectors/library-vectors/README.md` | R 43 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/transcription-parity/UPSTREAM.json` | R 2 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/transcription-parity/cohere-policy-vectors.json` | U 2 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/transcription-parity/formatting-and-language-vectors.json` | U 2 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/transcription-parity/parakeet-policy-vectors.json` | U 2 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/transcription-parity/vad-and-silence-vectors.json` | U 2 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Resources/transcription-parity/whistle-policy-vectors.json` | U 2, 7, 46, 115, 142, 237, 312, 394 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/SeamMergeTests.swift` | R 154 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/Search/SemanticSearchVectorTests.swift` | R 129 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/SpeechFeedTests.swift` | V 47 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/TranscriptionParityVectorTests.swift` | R 9 · U 56, 102, 171, 252, 292 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/TurnModelBoundaryTests.swift` | V 6 |
| `Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests/TurnModelVectorTests.swift` | V 5, 19 · U 17, 18 |
| `README.md` | R 6, 244, 464, 594 · D 44, 521, 529, 551 · V 288 · B 501 |
| `Sources/ZirmetoCore/DocumentState.swift` | F 9, 10 |
| `Sources/ZirmetoCore/OggOpus.swift` | F 135 |
| `Sources/ZirmetoCore/Transcript.swift` | F 30 |
| `Sources/ZirmetoCore/ZirmetoDocument+Reading.swift` | F 153 · R 218 |
| `Sources/ZirmetoCore/ZirmetoDocument+Writing.swift` | F 255 |
| `Sources/ZirmetoCore/ZirmetoDocument.swift` | F 38, 40 · T 43 |
| `Sources/ZirmetoCore/ZirmetoPayload.swift` | F 7, 8 |
| `Tests/ZirmetoCoreTests/ConformanceTests.swift` | T 66 · F 123, 124, 125 |
| `Tests/ZirmetoCoreTests/DerivedTagsTests.swift` | T 86, 88, 89, 90, 91, 92, 102, 199, 201, 205, 209, 210, 212, 265, 266, 281 |
| `Tests/ZirmetoCoreTests/DocumentStateTests.swift` | F 8 · T 51, 52 |
| `Tests/ZirmetoCoreTests/MeetingMetadataTests.swift` | T 23, 44, 45 |
| `Tests/ZirmetoCoreTests/OggOpusStreamTests.swift` | T 163 |
| `Tests/ZirmetoCoreTests/RecordingIdentityTests.swift` | T 55, 73, 78, 89, 90 · F 113 |
| `Tests/ZirmetoCoreTests/RecordingTimeTests.swift` | T 17, 28, 71, 76, 119, 147, 151, 154, 180, 183, 188 |
| `Tests/ZirmetoCoreTests/Resources/identity/UPSTREAM.json` | R 2 |
| `Tests/ZirmetoCoreTests/Resources/zip/REAL-WRITERS.md` | R 46 |
| `Tests/ZirmetoCoreTests/Support.swift` | R 6, 13, 18 |
| `Tests/ZirmetoCoreTests/TranscriptTests.swift` | F 13, 21, 34, 98, 99, 112 |
| `Tests/ZirmetoCoreTests/WordBodyBudgetTests.swift` | T 60, 85 · F 94, 95 |
| `Tests/ZirmetoCoreTests/ZirmetoDocumentCarryTests.swift` | F 7, 15 · V 26 · T 50, 74, 84, 88, 89 |
| `Tests/ZirmetoCoreTests/ZirmetoDocumentRetitleTests.swift` | T 26 · R 148, 198 · F 191, 200 |
| `Tests/ZirmetoCoreTests/ZirmetoDocumentTests.swift` | T 22, 61, 70, 71, 100, 101, 103, 104, 163, 164, 175, 189, 196, 199, 231, 236, 277 · F 129, 237, 240 |
| `Zirmeto/App/AppEnvironment.swift` | R 52 · D 491 |
| `Zirmeto/Features/Note/NoteScreenParts.swift` | R 30 |
| `Zirmeto/Resources/Licenses/Privacy.txt` | D 24, 25, 26, 32, 36 |
| `Zirmeto/Resources/Licenses/ThirdPartyNotices.txt` | B 3 · D 1022, 1030 |
| `ZirmetoShared/Brand/IOS-MAPPING.md` | R 3 |
| `ZirmetoShared/Brand/UPSTREAM.json` | R 2 |
| `ZirmetoShared/Brand/tokens.json` | U 2, 4 |
| `ZirmetoShared/ZirmetoTokens.swift` | R 2 |
| `ZirmetoTests/BrandTokenTests.swift` | R 99 |
| `ZirmetoTests/SpeechCompositionTests.swift` | D 124 |
| `ZirmetoTests/WhistleRecordingAdapterTests.swift` | R 308 |
| `contracts/cohere-strings/UPSTREAM.json` | R 2 |
| `contracts/cohere-strings/strings.json` | U 2514, 2528, 2549, 4482, 4707, 22628, 22671, 29001, 29035, 35013, 35759, 35773 · D 4197 · V 19883 · R 35571 |
| `contracts/import-types/UPSTREAM.json` | R 2 |
| `contracts/import-types/validate_import_types.py` | U 19 |
| `contracts/local-llm-tiers/UPSTREAM.json` | R 2 |
| `contracts/semantic-search-strings/UPSTREAM.json` | R 2 |
| `contracts/semantic-search-strings/strings.json` | U 2514, 2528, 2549, 4482, 4707, 22628, 22671, 29001, 29035, 35013, 35759, 35773 · D 4197 · V 19883 · R 35571 |
| `contracts/shared-strings/UPSTREAM.json` | R 2 |
| `contracts/wave5-strings/UPSTREAM.json` | R 2 |
| `contracts/wave5-strings/strings.json` | U 2514, 2528, 2549, 4482, 4707, 22628, 22671, 29001, 29035, 35013, 35759, 35773 · D 4197 · V 19883 · R 35571 |
| `docs/architecture.md` | R 38 · B 44 |
| `docs/bulk-transfer.md` | R 36 |
| `docs/ci-profile.md` | R 31, 32, 33, 34, 35, 36, 83 |
| `docs/differences.md` | R 3, 15, 55, 118, 592, 684, 831, 835, 838, 943 · F 49 · B 214 · D 233, 347 · T 595 |
| `docs/distribution.md` | B 41 · D 184 |
| `docs/format-pin.md` | R 3 |
| `docs/qa-handset-qualification-d1126.md` | R 6 |
| `docs/qa-phase1-d989.md` | R 4, 12, 15, 16, 17, 60 |
| `docs/shared-strings-pin.md` | R 3, 34, 46, 52, 57, 63, 69, 81, 85, 92, 111, 125 |
| `docs/simulator-gate.md` | R 14, 34, 44, 50 |
| `docs/validation.md` | R 51, 52 |
| `scripts/build-sherpa-xcframework.sh` | B 2 · R 4 |
| `scripts/check-brand-upstream.py` | R 2, 15, 26, 31, 40, 42, 51 |
| `scripts/ci-models.json` | D 2, 3, 4, 19, 30, 41, 52, 70, 88, 106, 124, 142, 153, 164 |
| `scripts/daily-testflight.py` | R 33 |
| `scripts/fetch-ci-models.py` | D 2, 14, 42 |
| `scripts/fetch-speaker-fixture.py` | R 78 |
| `scripts/generate-brand-colors.py` | H 32 · R 106, 138 |
| `scripts/generate-cohere-strings.py` | R 27 |
| `scripts/generate-export-strings.py` | U 18, 19, 39 · R 45 |
| `scripts/generate-library-strings.py` | R 49 |
| `scripts/generate-meeting-strings.py` | R 98 |
| `scripts/generate-semantic-search-strings.py` | R 30 |
| `scripts/generate-settings-strings.py` | U 108, 149 · R 140, 155 |
| `scripts/generate-status-badge-strings.py` | R 24 |
| `scripts/generate-wave5-strings.py` | R 53, 75 |
| `scripts/generate-wave6-strings.py` | R 67 |
| `scripts/import-contract.py` | R 20 |
| `scripts/native-common.sh` | R 2 |
| `scripts/native-dependencies.json` | B 4, 11, 19 |
| `scripts/pr-shots-local.py` | R 67, 159 |
| `scripts/pr-shots.py` | R 2 |
| `scripts/schema-test-requirements.txt` | R 4 |
| `scripts/sherpa-bench.sh` | R 24, 25, 76, 80 |
| `scripts/speaker-smoke.sh` | R 15, 16, 48, 52 |
| `scripts/test-brand-colors.py` | R 89 |
| `scripts/test-check-brand-upstream.py` | R 29, 40, 94, 98, 104, 105, 106, 107, 108, 109, 111 |
| `scripts/test-ci-runner-selection.py` | R 82, 83, 190, 193, 312, 313, 319, 332, 333, 340, 394, 398, 409, 460 |
| `scripts/test-cohere-strings.py` | R 2 |
| `scripts/test-remote.sh` | R 7, 28, 29, 30, 31 |
| `scripts/test-screenshot-refresh.py` | R 68, 192, 257 |
| `scripts/test-semantic-search-strings.py` | R 2 |
| `scripts/test-test-events.py` | R 117 |
| `scripts/test.sh` | R 401, 765, 768, 1376 |
| `scripts/verify-native-runtime.sh` | R 27, 56 |
