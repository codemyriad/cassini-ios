import Foundation
import CassiniNotebook

/// Rich passage-level result returned by `SemanticSearchService.searchPassages(...)`.
/// Ready to back both the Search UI and a future edge LLM `search_passages` tool.
public struct SemanticPassageMatch: Hashable, Sendable {
    public var recordingID: String
    public var noteID: UUID?
    public var ordinal: Int
    public var speakerID: String
    public var resolvedSpeakerID: String
    public var turnIDs: [Int]
    public var positions: [Int]
    public var text: String
    public var startMs: Int64
    public var endMs: Int64
    public var score: RRFScore
    public var lexicalRank: Int?
    public var denseRank: Int?

    public init(
        recordingID: String,
        noteID: UUID?,
        ordinal: Int,
        speakerID: String,
        resolvedSpeakerID: String,
        turnIDs: [Int],
        positions: [Int],
        text: String,
        startMs: Int64,
        endMs: Int64,
        score: RRFScore,
        lexicalRank: Int?,
        denseRank: Int?
    ) {
        self.recordingID = recordingID
        self.noteID = noteID
        self.ordinal = ordinal
        self.speakerID = speakerID
        self.resolvedSpeakerID = resolvedSpeakerID
        self.turnIDs = turnIDs
        self.positions = positions
        self.text = text
        self.startMs = startMs
        self.endMs = endMs
        self.score = score
        self.lexicalRank = lexicalRank
        self.denseRank = denseRank
    }
}

/// Off-UI-thread semantic search & indexing service (`contract/SEMANTIC-SEARCH.md`).
///
/// Coordinates:
/// - `turn-1` passage extraction and `EmbedKey`-partitioned local cache (`SemanticSearchCache`),
/// - batch-size-1 `EmbeddingGemma 2` (`q4`) inference via `TextEmbeddingProvider`,
/// - ASR/diarization preemption (yields and releases session memory before either starts),
/// - thermal/memory-pressure suspension and key-rechecked resumption,
/// - `search_passages(query, speaker?, date_from?, date_to?, recording_id?)` with live visibility, speaker merge
///   replay, background-speaker exclusion, and Hybrid lexical/dense RRF (`k=60`).
public actor SemanticSearchService {
    private let cache: SemanticSearchCache
    private let embedder: any TextEmbeddingProvider
    private let pressure: SemanticIndexPressure

    /// In-memory cache of verified `CachedRecordingIndex` by recording ID.
    private var memoryCache: [String: CachedRecordingIndex] = [:]
    /// Latest known notes snapshot for background indexing / resumption.
    private var latestNotes: [Note] = []
    /// Active preemption leases (ASR / diarization). While > 0, embedding inference is suspended and unloaded.
    private var preemptionDepth = 0
    /// Running background indexing task, if any.
    private var indexingTask: Task<Void, Never>?
    /// Whether queued work should resume once pressure or preemption clears.
    private var hasPendingWork = false

    public init(
        cache: SemanticSearchCache,
        embedder: any TextEmbeddingProvider,
        pressure: SemanticIndexPressure = SemanticIndexPressure()
    ) {
        self.cache = cache
        self.embedder = embedder
        self.pressure = pressure
    }

    public var isSuspended: Bool {
        pressure.suspendReason(preempted: preemptionDepth > 0) != nil
    }

    // MARK: - Query API (`search_passages`)

    /// Implements `search_passages(query, speaker?, date_from?, date_to?, recording_id?)` over `notes`.
    /// Always evaluates current recording visibility, local recorded date, D24 speaker merges, and R7.4 background flags.
    public func searchPassages(
        query: String,
        speaker: SemanticSpeakerFilter? = nil,
        dateFrom: String? = nil,
        dateTo: String? = nil,
        recordingID: String? = nil,
        limit: Int? = nil,
        notes: [Note],
        calendar: Calendar = .current
    ) async -> [SemanticPassageMatch] {
        let trimmed = SemanticSearchContract.trimASCIIWhitespace(query)
        guard !trimmed.isEmpty else { return [] }

        let filters = SemanticSearchFilters(
            speaker: speaker,
            dateFrom: dateFrom,
            dateTo: dateTo,
            recordingID: recordingID
        )
        if let from = dateFrom, let to = dateTo, SemanticSearchContract.utf8LessThan(to, from) {
            return []
        }

        let lexicalQuery = SearchQuery(trimmed)
        let modelRev = await embedder.modelRevision()

        // Embed the query only when dense search is available and not suspended under pressure/preemption.
        var queryVector: [Int8]?
        if modelRev != nil, !isSuspended {
            queryVector = try? await embedder.embedQuery(trimmed)
        }

        var candidates: [SemanticSearchCandidate] = []
        var meetings: [String: SemanticMeetingMetadata] = [:]
        var passageLookup: [String: [Int: (noteID: UUID, passage: SemanticPassage)]] = [:]

        for note in notes {
            let rid = note.id.uuidString
            let visible = note.trashedAt == nil
            let metadata = SemanticMeetingMetadata.from(note)
            meetings[rid] = metadata

            // Skip expensive passage extraction for invisible recordings; visibility is still enforced in retrieval.
            guard visible else { continue }
            if let filterRID = recordingID, filterRID != rid { continue }
            if let speakerFilter = speaker, speakerFilter.recordingID != rid { continue }

            let isoDate = Self.isoCalendarDate(for: note, calendar: calendar)
            let items = SemanticPassageChunker.wordItems(from: note)
            guard !items.isEmpty else { continue }

            let payloadSHA = SemanticSearchContract.payloadSHA256(for: items)
            let expectedKey = modelRev.map { SemanticSearchContract.embedKey(payloadSHA256: payloadSHA, modelRevision: $0) }

            let cached: CachedRecordingIndex?
            if let expectedKey {
                cached = loadCached(recordingID: rid, expectedEmbedKey: expectedKey)
            } else {
                cached = nil
            }

            let passages: [SemanticPassage]
            if let cached {
                passages = cached.passages
            } else {
                // Lexical-only fallback during download, rebuild, or suspended inference.
                passages = SemanticPassageChunker.chunk(recordingID: rid, items: items) { text in
                    2 + 8 + text.split(separator: " ").count
                }
            }

            var perRecordingMap: [Int: (UUID, SemanticPassage)] = [:]
            perRecordingMap.reserveCapacity(passages.count)

            for (index, passage) in passages.enumerated() {
                perRecordingMap[passage.ordinal] = (note.id, passage)
                let lexicalScore = lexicalQuery.flatMap { PassageLexicalScorer.score(passageText: passage.text, query: $0) }
                let denseScore: Double?
                if let queryVector, let cached {
                    denseScore = cached.cosine(at: index, queryVector: queryVector)
                } else {
                    denseScore = nil
                }
                if lexicalScore != nil || denseScore != nil {
                    candidates.append(SemanticSearchCandidate(
                        recordingID: rid,
                        ordinal: passage.ordinal,
                        speakerID: passage.speakerID,
                        date: isoDate,
                        lexicalScore: lexicalScore,
                        denseScore: denseScore,
                        visible: visible
                    ))
                }
            }
            passageLookup[rid] = perRecordingMap
        }

        let hits = SemanticSearchRetrieval.searchPassages(
            query: trimmed,
            rows: candidates,
            filters: filters,
            meetings: meetings,
            limit: limit
        )

        var resolvedCache: [String: [Data: String]] = [:]
        return hits.compactMap { hit in
            guard let entry = passageLookup[hit.recordingID]?[hit.ordinal] else { return nil }
            let resolvedMap: [Data: String]
            if let existing = resolvedCache[hit.recordingID] {
                resolvedMap = existing
            } else {
                let computed = meetings[hit.recordingID]?.resolvedSpeakers() ?? [:]
                resolvedCache[hit.recordingID] = computed
                resolvedMap = computed
            }
            let resolvedSpeaker = resolvedMap[Data(entry.passage.speakerID.utf8)] ?? entry.passage.speakerID
            return SemanticPassageMatch(
                recordingID: hit.recordingID,
                noteID: entry.noteID,
                ordinal: hit.ordinal,
                speakerID: entry.passage.speakerID,
                resolvedSpeakerID: resolvedSpeaker,
                turnIDs: entry.passage.turnIDs,
                positions: entry.passage.positions,
                text: entry.passage.text,
                startMs: entry.passage.startMs,
                endMs: entry.passage.endMs,
                score: hit.score,
                lexicalRank: hit.lexicalRank,
                denseRank: hit.denseRank
            )
        }
    }

    // MARK: - Background Indexing, Serialization & Pressure Handling

    /// Updates the known library notes, evicts removed notes, and queues background dense indexing.
    public func syncNotes(_ notes: [Note]) {
        latestNotes = notes
        let liveIDs = Set(notes.filter { $0.trashedAt == nil }.map { $0.id.uuidString })
        for cachedID in Array(memoryCache.keys) where !liveIDs.contains(cachedID) {
            memoryCache.removeValue(forKey: cachedID)
        }
        cache.prune(keeping: liveIDs)
        hasPendingWork = true
        startIndexingIfAllowed()
    }

    /// Runs indexing to completion (or until suspended/preempted/cancelled) for `notes`. Useful for deterministic tests.
    public func indexNow(_ notes: [Note]) async {
        latestNotes = notes
        let liveIDs = Set(notes.filter { $0.trashedAt == nil }.map { $0.id.uuidString })
        for cachedID in Array(memoryCache.keys) where !liveIDs.contains(cachedID) {
            memoryCache.removeValue(forKey: cachedID)
        }
        cache.prune(keeping: liveIDs)
        hasPendingWork = true
        if let existing = indexingTask {
            await existing.value
        }
        if hasPendingWork, !isSuspended {
            startIndexingIfAllowed()
            await indexingTask?.value
        }
    }

    /// Evicts a single recording from both memory and disk caches.
    public func evict(recordingID: String) {
        memoryCache.removeValue(forKey: recordingID)
        cache.evict(recordingID: recordingID)
    }

    /// Preempts background embedding work and releases the ONNX Runtime session before ASR or diarization starts.
    public func beginPreemption() async {
        preemptionDepth += 1
        indexingTask?.cancel()
        await indexingTask?.value
        indexingTask = nil
        await embedder.unload()
    }

    /// Ends an ASR/diarization preemption lease and resumes queued indexing if pressure has cleared.
    public func endPreemption() {
        preemptionDepth = max(0, preemptionDepth - 1)
        if preemptionDepth == 0, hasPendingWork {
            startIndexingIfAllowed()
        }
    }

    /// Convenience one-shot preemption (cancels current work and releases session memory immediately).
    public func preempt() async {
        indexingTask?.cancel()
        await indexingTask?.value
        indexingTask = nil
        await embedder.unload()
    }

    /// Called when thermal state or memory pressure changes. Suspends & unloads under pressure, or resumes once clear.
    public func pressureChanged() async {
        if isSuspended {
            indexingTask?.cancel()
            await indexingTask?.value
            indexingTask = nil
            await embedder.unload()
        } else if hasPendingWork {
            startIndexingIfAllowed()
        }
    }

    // MARK: - Internals

    private func startIndexingIfAllowed() {
        guard !isSuspended, indexingTask == nil else { return }
        indexingTask = Task { [weak self] in
            guard let self else { return }
            await self.runIndexingPass()
            await self.clearIndexingTask()
        }
    }

    private func clearIndexingTask() {
        indexingTask = nil
    }

    private func runIndexingPass() async {
        guard !isSuspended else {
            await embedder.unload()
            return
        }
        guard let modelRev = await embedder.modelRevision() else {
            hasPendingWork = false
            return
        }

        let snapshot = latestNotes
        var allComplete = true

        for note in snapshot {
            if Task.isCancelled || isSuspended {
                allComplete = false
                await embedder.unload()
                return
            }
            guard note.trashedAt == nil else { continue }
            let rid = note.id.uuidString
            let items = SemanticPassageChunker.wordItems(from: note)
            guard !items.isEmpty else { continue }

            let payloadSHA = SemanticSearchContract.payloadSHA256(for: items)
            let key = SemanticSearchContract.embedKey(payloadSHA256: payloadSHA, modelRevision: modelRev)

            if loadCached(recordingID: rid, expectedEmbedKey: key) != nil {
                continue
            }

            // Compute token counts using the active provider's tokenizer.
            var tokenCountCache: [String: Int] = [:]
            var passages: [SemanticPassage] = []
            // Pre-fetch token counts? Since chunker is synchronous, we resolve token counts cleanly per word/slice.
            // To keep chunking exact with the provider's tokenizer, pre-warm via a helper or use synchronous token budget.
            passages = await chunkWithProvider(recordingID: rid, items: items, tokenCountCache: &tokenCountCache)

            var vectorSlots: [Int?] = []
            vectorSlots.reserveCapacity(passages.count)
            var packedVectors: [Int8] = []
            var nextSlot = 0

            for passage in passages {
                if Task.isCancelled || isSuspended {
                    allComplete = false
                    await embedder.unload()
                    return
                }
                guard passage.denseEligible else {
                    vectorSlots.append(nil)
                    continue
                }
                do {
                    if let vector = try await embedder.embedPassage(passage.text),
                       vector.count == SemanticSearchContract.mrlDimension {
                        vectorSlots.append(nextSlot)
                        packedVectors.append(contentsOf: vector)
                        nextSlot += 1
                    } else {
                        vectorSlots.append(nil)
                    }
                } catch {
                    allComplete = false
                    await embedder.unload()
                    return
                }
            }

            let record = CachedRecordingIndex(
                recordingID: rid,
                embedKey: key,
                passages: passages,
                vectorSlots: vectorSlots,
                packedVectors: packedVectors
            )

            // Atomically publish ONLY if the recording still exists in `latestNotes` with the exact same EmbedKey.
            let published = (try? cache.publish(record) {
                self.currentEmbedKey(for: rid, modelRevision: modelRev) == key
            }) ?? false

            if published {
                memoryCache[rid] = record
            }
        }

        hasPendingWork = !allComplete
    }

    private func chunkWithProvider(
        recordingID: String,
        items: [SemanticWordItem],
        tokenCountCache: inout [String: Int]
    ) async -> [SemanticPassage] {
        // First build candidate passages with a conservative word-count pass; if any passage exceeds the tokenizer's
        // 512-token budget, re-chunk its words with exact token counts from the provider.
        let initial = SemanticPassageChunker.chunk(recordingID: recordingID, items: items) { text in
            2 + 8 + text.split(separator: " ").count
        }
        var needsExactRefinement = false
        for passage in initial {
            let count = await embedder.passageTokenCount(passage.text)
            tokenCountCache[passage.text] = count
            if count > SemanticSearchContract.maxInputTokens {
                needsExactRefinement = true
            }
        }
        guard needsExactRefinement else { return initial }

        // Compute per-word token costs for exact re-chunking on overflowing passages.
        var wordCosts: [String: Int] = [:]
        for item in items {
            let trimmed = SemanticSearchContract.trimASCIIWhitespace(item.text)
            guard !trimmed.isEmpty, wordCosts[trimmed] == nil else { continue }
            let singleCost = await embedder.passageTokenCount(trimmed)
            wordCosts[trimmed] = max(1, singleCost - 10)
        }
        let prefixOverhead = await embedder.passageTokenCount("")
        return SemanticPassageChunker.chunk(recordingID: recordingID, items: items) { text in
            if let exact = tokenCountCache[text] { return exact }
            var total = prefixOverhead
            for part in text.split(separator: " ") {
                total += wordCosts[String(part)] ?? 1
            }
            return total
        }
    }

    private func currentEmbedKey(for recordingID: String, modelRevision: String) -> String? {
        guard let note = latestNotes.first(where: { $0.id.uuidString == recordingID && $0.trashedAt == nil }) else {
            return nil
        }
        let items = SemanticPassageChunker.wordItems(from: note)
        guard !items.isEmpty else { return nil }
        let payloadSHA = SemanticSearchContract.payloadSHA256(for: items)
        return SemanticSearchContract.embedKey(payloadSHA256: payloadSHA, modelRevision: modelRevision)
    }

    private func loadCached(recordingID: String, expectedEmbedKey: String) -> CachedRecordingIndex? {
        if let inMemory = memoryCache[recordingID] {
            if inMemory.embedKey == expectedEmbedKey {
                return inMemory
            }
            memoryCache.removeValue(forKey: recordingID)
        }
        if let fromDisk = cache.load(recordingID: recordingID, expectedEmbedKey: expectedEmbedKey) {
            memoryCache[recordingID] = fromDisk
            return fromDisk
        }
        return nil
    }

    private static func isoCalendarDate(for note: Note, calendar: Calendar) -> String? {
        guard let day = note.meetingTime.day(in: calendar) else { return nil }
        return String(format: "%04d-%02d-%02d", day.year, day.month, day.day)
    }
}
