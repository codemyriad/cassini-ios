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
/// - batch-size-1 `EmbeddingGemma 2` (`int8`, D119.1) inference via `TextEmbeddingProvider`,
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
    /// Monotonic generation incremented on every `syncNotes` / `indexNow` update so an in-flight pass drains
    /// newer library updates before clearing pending work.
    private var notesGeneration: UInt64 = 0
    /// Highest `notesGeneration` completely indexed (or skipped because model is unavailable).
    private var completedGeneration: UInt64 = 0
    /// Highest `notesGeneration` that aborted due to a non-cancellation inference/session failure.
    /// Prevents automatic tight-loop retries of the same failing generation until newer work or an explicit recovery trigger arrives.
    private var failedGeneration: UInt64 = 0
    /// Active preemption leases (ASR / diarization / model removal). While > 0, embedding inference is suspended and unloaded.
    private var preemptionDepth = 0
    /// Background suspension lease held from `enterBackground()` until `becameActive()`.
    private var isBackgroundSuspended = false
    /// Running background indexing task, if any, paired with its monotonic handle generation.
    private var indexingTask: Task<Void, Never>?
    private var indexingTaskGeneration: UInt64 = 0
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
        pressure.suspendReason(preempted: preemptionDepth > 0, backgrounded: isBackgroundSuspended) != nil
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
        notesGeneration &+= 1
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
        notesGeneration &+= 1
        let target = notesGeneration
        latestNotes = notes
        let liveIDs = Set(notes.filter { $0.trashedAt == nil }.map { $0.id.uuidString })
        for cachedID in Array(memoryCache.keys) where !liveIDs.contains(cachedID) {
            memoryCache.removeValue(forKey: cachedID)
        }
        cache.prune(keeping: liveIDs)
        hasPendingWork = true
        startIndexingIfAllowed()
        while let task = indexingTask {
            await task.value
            if isSuspended || completedGeneration >= target || failedGeneration >= target { break }
            if hasPendingWork { startIndexingIfAllowed() }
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
        await cancelIndexingTaskAndUnload()
    }

    /// Ends an ASR/diarization preemption lease and resumes queued indexing if pressure has cleared.
    public func endPreemption() {
        preemptionDepth = max(0, preemptionDepth - 1)
        if preemptionDepth == 0, hasPendingWork {
            startIndexingIfAllowed()
        }
    }

    /// Suspends background indexing when the app moves to the background, holding a background suspension lease
    /// until `becameActive()` is called. Cancels any in-flight indexing task and unloads the embedding session.
    public func enterBackground() async {
        isBackgroundSuspended = true
        await cancelIndexingTaskAndUnload()
    }

    /// Releases the background suspension lease when the app becomes active and resumes queued indexing
    /// if no other suspension or pressure condition is active.
    public func becameActive() async {
        isBackgroundSuspended = false
        if isSuspended {
            await cancelIndexingTaskAndUnload()
        } else if hasPendingWork {
            startIndexingIfAllowed()
        }
    }

    /// Called when thermal state or memory pressure changes. Suspends & unloads under pressure, or resumes once clear.
    public func pressureChanged() async {
        if isSuspended {
            await cancelIndexingTaskAndUnload()
        } else if hasPendingWork {
            startIndexingIfAllowed()
        }
    }

    /// Explicit recovery trigger after an inference/session failure or when the model becomes available.
    public func retryIndexing() {
        guard !latestNotes.isEmpty else { return }
        notesGeneration &+= 1
        hasPendingWork = true
        startIndexingIfAllowed()
    }

    /// Called when the semantic search model becomes available (e.g. after download completes in Settings).
    /// Schedules background indexing over the latest known notes snapshot.
    public func modelAvailabilityChanged() {
        retryIndexing()
    }

    /// Called after the semantic search model has been removed from disk. Unloads any live session and clears
    /// in-memory vectors so subsequent queries fall back cleanly to lexical search.
    public func modelRemoved() async {
        hasPendingWork = false
        await cancelIndexingTaskAndUnload()
        memoryCache.removeAll()
    }

    // MARK: - Internals

    private func cancelIndexingTaskAndUnload() async {
        if let task = indexingTask {
            let gen = indexingTaskGeneration
            task.cancel()
            await task.value
            if indexingTaskGeneration == gen {
                indexingTask = nil
            }
        }
        await embedder.unload()
    }

    private func startIndexingIfAllowed() {
        guard !isSuspended, indexingTask == nil else { return }
        indexingTaskGeneration &+= 1
        let taskGen = indexingTaskGeneration
        indexingTask = Task { [weak self] in
            guard let self else { return }
            await self.runIndexingPass()
            await self.clearIndexingTask(generation: taskGen)
        }
    }

    private func clearIndexingTask(generation: UInt64) {
        guard indexingTaskGeneration == generation else { return }
        indexingTask = nil
        if hasPendingWork, !isSuspended {
            startIndexingIfAllowed()
        }
    }

    private func runIndexingPass() async {
        while true {
            guard !Task.isCancelled, !isSuspended else {
                await embedder.unload()
                return
            }

            let targetGeneration = notesGeneration
            let snapshot = latestNotes

            guard let modelRev = await embedder.modelRevision() else {
                if notesGeneration == targetGeneration {
                    completedGeneration = targetGeneration
                    hasPendingWork = false
                }
                return
            }
            if Task.isCancelled || isSuspended {
                await embedder.unload()
                return
            }

            for note in snapshot {
                if Task.isCancelled || isSuspended {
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

                guard let passages = await chunkWithProvider(recordingID: rid, items: items) else {
                    await embedder.unload()
                    return
                }

                var vectorSlots: [Int?] = []
                vectorSlots.reserveCapacity(passages.count)
                var packedVectors: [Int8] = []
                var nextSlot = 0

                for passage in passages {
                    if Task.isCancelled || isSuspended {
                        await embedder.unload()
                        return
                    }
                    guard passage.denseEligible else {
                        vectorSlots.append(nil)
                        continue
                    }
                    do {
                        let vector = try await embedder.embedPassage(passage.text)
                        if Task.isCancelled || isSuspended {
                            await embedder.unload()
                            return
                        }
                        if let vector, vector.count == SemanticSearchContract.mrlDimension {
                            vectorSlots.append(nextSlot)
                            packedVectors.append(contentsOf: vector)
                            nextSlot += 1
                        } else {
                            vectorSlots.append(nil)
                        }
                    } catch {
                        await embedder.unload()
                        if error is CancellationError || Task.isCancelled || isSuspended {
                            return
                        }
                        failedGeneration = targetGeneration
                        if notesGeneration == targetGeneration {
                            hasPendingWork = false
                        }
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

            if notesGeneration == targetGeneration {
                completedGeneration = targetGeneration
                hasPendingWork = false
                return
            }
            // Newer notes arrived during this pass; loop to drain the latest generation.
        }
    }

    private func chunkWithProvider(
        recordingID: String,
        items: [SemanticWordItem]
    ) async -> [SemanticPassage]? {
        if Task.isCancelled || isSuspended { return nil }

        // First build candidate passages with a conservative word-count pass (bounded by 200 words <= 512 tokens,
        // so it never over-splits); if any emitted passage exceeds the tokenizer's 512-token budget, re-chunk with
        // exact tokenizer counts on every candidate prefix and emitted passage.
        let initial = SemanticPassageChunker.chunk(recordingID: recordingID, items: items) { text in
            2 + 8 + text.split(separator: " ").count
        }
        var tokenCountCache: [String: Int] = [:]
        var needsExactRefinement = false
        for passage in initial {
            if Task.isCancelled || isSuspended { return nil }
            let count: Int
            if let cached = tokenCountCache[passage.text] {
                count = cached
            } else {
                count = await embedder.passageTokenCount(passage.text)
                if Task.isCancelled || isSuspended { return nil }
                tokenCountCache[passage.text] = count
            }
            if count > SemanticSearchContract.maxInputTokens {
                needsExactRefinement = true
                break
            }
        }
        guard needsExactRefinement else { return initial }

        do {
            return try await SemanticPassageChunker.chunk(recordingID: recordingID, items: items) { text in
                if Task.isCancelled || isSuspended { throw CancellationError() }
                if let cached = tokenCountCache[text] { return cached }
                let count = await embedder.passageTokenCount(text)
                if Task.isCancelled || isSuspended { throw CancellationError() }
                tokenCountCache[text] = count
                return count
            }
        } catch {
            return nil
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
