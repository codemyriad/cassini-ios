import Foundation
import ZirmetoNotebook

/// The queue around Recently Deleted: a note that goes there, comes back, or is deleted for good.
///
/// Touches: `trashed` (through `markTrashed`, and removed on Restore and delete), `active` to stop its job,
/// `unresolvedSystemStops` (a deleted note's is dropped), and the queue writes inside `lock`'s section.
extension TranscriptionCoordinator {
    /// Before a note goes to Recently Deleted: a running job stops and keeps its progress, a queued job leaves the
    /// queue (its `work/` stays for Restore), any other job stays. Returns what the note should remember for Restore.
    public func moveToTrash(_ noteID: UUID) -> TrashedJob? {
        markTrashed(noteID)
        // TrashService excludes the recording in progress. Moving a different
        // note must not cancel the live follower.
        if let current = active, current.noteID == noteID {
            current.stop.stop(.pause(.user))
            return TrashedJob(state: .paused, kind: current.job.kind, recognizer: current.job.recognizer,
                              transcriptStyle: current.job.transcriptStyle)
        }
        guard let job = state.jobs[noteID] else { return nil }
        if job.state == .queued {
            Task {
                await lock.run {
                    // An Undo that ran first queued the note again: that job stays.
                    if trashed.contains(noteID), await parts.jobs.job(noteID)?.state == .queued {
                        await write { try await $0.remove(noteID) }
                    }
                    await refresh()
                }
            }
        }
        return TrashedJob(state: job.state, kind: job.kind, recognizer: job.recognizer, transcriptStyle: job.transcriptStyle)
    }

    /// Undo and Restore: a job that was queued when the note was trashed is queued again at the back, in the language
    /// its saved progress began in (else the Settings one), and the queue starts as after a Transcribe.
    public func restore(_ noteID: UUID, trashedJob: TrashedJob?) async {
        trashed.remove(noteID)
        await readiness.wait()
        guard let trashedJob, trashedJob.state == .queued, await parts.notes.note(noteID) != nil else {
            await refresh()
            return
        }
        let language = await language(for: noteID, kind: trashedJob.kind) ?? ""
        let requeued = await lock.run {
            let checkpoint = await parts.checkpoints.status(of: noteID)
            let recognizer: String?
            if let stored = trashedJob.recognizer { recognizer = stored }
            else { recognizer = await parts.checkpoints.recognizer(of: noteID) }
            let job = await write {
                try await $0.requeueAtBack(noteID, kind: trashedJob.kind, language: language,
                                           checkpoint: checkpoint, now: parts.clock.now, recognizer: recognizer,
                                           transcriptStyle: trashedJob.transcriptStyle)
            }
            await mirror(noteID)
            await refresh()
            return job != nil
        }
        if requeued, await consent(for: noteID).allows(trashedJob.kind, language), settings.queueHold == nil { drain() }
    }

    /// The first step of a permanent delete: stops the job if it runs, then removes it.
    public func forget(_ noteID: UUID) async {
        await cancel(noteID, discard: false)
        await lock.run {
            await write { try await $0.remove(noteID) }
            // Its job is gone: a system stop of it has nothing left to recover.
            if await parts.jobs.job(noteID) == nil { unresolvedSystemStops.remove(noteID) }
            await refresh()
        }
        trashed.remove(noteID)
    }
}
