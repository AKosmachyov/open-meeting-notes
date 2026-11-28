import Foundation
import Observation

@MainActor @Observable final class SeriesModel {
    private let loadSeries: () async throws -> [MeetingSeries]
    private let loadMeetings: () async throws -> [Meeting]
    private let saveSeries: (MeetingSeries) async throws -> Void
    private let deleteSeries: (UUID) async throws -> Void
    private(set) var series: [MeetingSeries] = []
    private(set) var meetings: [Meeting] = []
    private(set) var error: String?
    init(loadSeries: @escaping () async throws -> [MeetingSeries], loadMeetings: @escaping () async throws -> [Meeting],
         save: @escaping (MeetingSeries) async throws -> Void, delete: @escaping (UUID) async throws -> Void) {
        self.loadSeries = loadSeries; self.loadMeetings = loadMeetings; self.saveSeries = save; self.deleteSeries = delete
    }
    func refresh() async {
        do { series = try await loadSeries().sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }; meetings = try await loadMeetings(); error = nil }
        catch { self.error = "Recurring meetings or pending voice-profile cleanup could not be loaded. Try again." }
    }
    func save(_ item: MeetingSeries) async -> Bool {
        do { try await saveSeries(item); await refresh(); return true }
        catch SeriesProfileCoordinator.Error.cleanupPending { self.error = "The series was saved, but voice-profile cleanup needs retry. Reopen Recurring Meetings."; return false }
        catch { self.error = "Check the title, participant names, language codes and schedule."; return false }
    }
    func delete(_ id: UUID) async {
        do { try await deleteSeries(id); await refresh() }
        catch SeriesProfileCoordinator.Error.cleanupPending { await refresh(); self.error = "The series was removed, but voice-profile cleanup needs retry. Reopen Recurring Meetings." }
        catch { self.error = "The recurring meeting could not be removed." }
    }
}
