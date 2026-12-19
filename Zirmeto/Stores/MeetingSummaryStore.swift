import Foundation
import Observation
import ZirmetoEngine

/// Observable UI adapter over `MeetingSummaryService` for the Meeting screen.
@MainActor @Observable final class MeetingSummaryStore {
    @ObservationIgnored private let service: MeetingSummaryService?
    private(set) var states: [UUID: SummaryState] = [:]

    init(service: MeetingSummaryService? = nil) {
        self.service = service
    }

    func state(for noteID: UUID) -> SummaryState {
        states[noteID] ?? .idle
    }

    func updateState(_ state: SummaryState, for noteID: UUID) {
        if state == .idle {
            states.removeValue(forKey: noteID)
        } else {
            states[noteID] = state
        }
    }

    func summarize(noteID: UUID) {
        guard let service else {
            states[noteID] = .failed(.runtimeUnavailable)
            return
        }
        Task {
            await service.summarize(noteID: noteID)
        }
    }

    func cancel(noteID: UUID) {
        guard let service else {
            states.removeValue(forKey: noteID)
            return
        }
        Task {
            await service.cancel(noteID: noteID)
        }
    }
}
