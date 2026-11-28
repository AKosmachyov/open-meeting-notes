import Foundation

private enum TestError: Error { case write }
@main struct RecordingSessionStorageCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("session-storage-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = LocalMeetingRepository(root: root)
        let id = UUID(), revision = UUID()
        var original = Meeting(id: id, title: "Session", createdAt: .now, audioRevisionID: revision)
        try await repo.save(original)
        do { try await repo.updateRecordingSession(meetingID: id, revisionID: revision, state: .paused, activeDuration: 0); fatalError("Invalid initial transition") }
        catch RecordingSessionStoreError.invalidTransition {}
        try await repo.updateRecordingSession(meetingID: id, revisionID: revision, state: .recording, activeDuration: 0)
        try await repo.updateRecordingSession(meetingID: id, revisionID: revision, state: .paused, activeDuration: 1.2)
        original.title = "Renamed"
        try await repo.save(original)
        var saved = try await LocalMeetingRepository(root: root).list()[0]
        precondition(saved.title == "Renamed" && saved.recordingSession == RecordingSessionMetadata(state: .paused, activeDuration: 1.2))
        do { try await repo.updateRecordingSession(meetingID: id, revisionID: revision, state: .recording, activeDuration: 1.1); fatalError("Duration moved backwards") }
        catch RecordingSessionStoreError.invalidDuration {}
        do { try await repo.updateRecordingSession(meetingID: id, revisionID: UUID(), state: .recording, activeDuration: 1.2); fatalError("Stale revision accepted") }
        catch ProcessingError.staleInput {}
        let failing = LocalMeetingRepository(root: root, writeData: { _, _ in throw TestError.write })
        do { try await failing.updateRecordingSession(meetingID: id, revisionID: revision, state: .recording, activeDuration: 1.2); fatalError("Write failure ignored") }
        catch TestError.write {}
        saved = try await LocalMeetingRepository(root: root).list()[0]
        precondition(saved.recordingSession?.state == .paused)
        try await repo.updateRecordingSession(meetingID: id, revisionID: revision, state: .recording, activeDuration: 1.2)
        try await repo.updateRecordingSession(meetingID: id, revisionID: revision, state: .finished, activeDuration: 2.4)
        try await repo.updateRecordingSession(meetingID: id, revisionID: revision, state: .finished, activeDuration: 2.4)
        do { try await repo.updateRecordingSession(meetingID: id, revisionID: revision, state: .recording, activeDuration: 2.4); fatalError("Terminal state reopened") }
        catch RecordingSessionStoreError.invalidTransition {}
        saved = try await LocalMeetingRepository(root: root).list()[0]
        precondition(saved.recordingSession == RecordingSessionMetadata(state: .finished, activeDuration: 2.4))
        print("Recording session storage checks passed")
    }
}
