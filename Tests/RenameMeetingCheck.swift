import Foundation

@main struct RenameMeetingCheck {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rename-meeting-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = LocalMeetingRepository(root: root)
        let id = UUID(), revision = UUID(), job = UUID()
        try await repo.save(Meeting(id: id, title: "Original", createdAt: .now, audioRevisionID: revision))
        try await repo.enqueue(meetingID: id, job: ProcessingJob(id: job, state: .queued, inputRevisionID: revision))
        let rename = RenameMeeting(store: repo)
        try await rename(id: id, title: "  Renamed  ")
        let result = try await LocalMeetingRepository(root: root).list()[0]
        precondition(result.title == "Renamed" && result.audioRevisionID == revision && result.jobs.first?.id == job)
        do { try await rename(id: id, title: " \n "); fatalError("Empty title accepted") } catch MeetingEditingError.invalidTitle {}
        do { try await rename(id: UUID(), title: "Missing"); fatalError("Unknown meeting renamed") } catch ProcessingError.meetingNotFound {}
        let unchanged = try await repo.list()[0]
        precondition(unchanged == result)
        print("Meeting rename checks passed")
    }
}
