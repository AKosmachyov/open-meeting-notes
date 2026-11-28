import Foundation

private enum Failure: Error { case injected }

@main struct RecordingRecoveryStorageCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-store-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = LocalMeetingRepository(root: root)
        let id = UUID(), revision = UUID(), source = UUID(), first = UUID(), second = UUID()
        let chunk1 = AudioChunk(id: first, relativePath: "\(id)/\(source)/\(first).caf", originalRange: AudioRange(start: 0, end: 1))
        let chunk2 = AudioChunk(id: second, relativePath: "\(id)/\(source)/\(second).caf", originalRange: AudioRange(start: 1, end: 2))
        let directory = root.appendingPathComponent("audio/\(id)/\(source)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data([1]).write(to: directory.appendingPathComponent("\(first).caf"))
        try Data([2]).write(to: directory.appendingPathComponent("\(second).caf"))
        try await repository.save(Meeting(id: id, title: "Test", createdAt: .now, audioRevisionID: revision))
        try await repository.updateRecordingSession(meetingID: id, revisionID: revision, state: .recording, activeDuration: 0)
        try await repository.appendRecordingChunk(meetingID: id, revisionID: revision, sourceID: source, sourceKind: "microphone", chunk: chunk1, gaps: [])
        try await repository.appendRecordingChunk(meetingID: id, revisionID: revision, sourceID: source, sourceKind: "microphone", chunk: chunk2, gaps: [])
        try FileManager.default.removeItem(at: directory.appendingPathComponent("\(second).caf"))
        let old = try await repository.list()[0]
        let oldPlan = try RecordingRecoveryPlan.make(meeting: old, availability: [first: .readable, second: .missing])!
        try await repository.updateRecordingSession(meetingID: id, revisionID: revision, state: .paused, activeDuration: 2)
        do { try await repository.commitRecovery(oldPlan, expected: old); fatalError("Stale inspection accepted") }
        catch LocalMeetingRepository.StorageError.recoveryConflict {}
        let expected = try await repository.list()[0]
        let plan = try RecordingRecoveryPlan.make(meeting: expected, availability: [first: .readable, second: .missing])!
        let failing = LocalMeetingRepository(root: root, writeData: { _, _ in throw Failure.injected })
        do { try await failing.commitRecovery(plan, expected: expected); fatalError("Write failure ignored") } catch Failure.injected {}
        let unchanged = try await repository.list()[0]
        precondition(unchanged == expected)
        try await repository.commitRecovery(plan, expected: expected)
        let reopened = try await LocalMeetingRepository(root: root).list()[0]
        precondition(reopened.audio == expected.audio && reopened.recordingSession?.state == .failed)
        precondition(reopened.recordingRecovery?.readableChunkIDs == [first] && reopened.recordingRecovery?.unavailable.first?.chunkID == second)
        do { try await repository.commitRecovery(plan, expected: expected); fatalError("Duplicate recovery accepted") }
        catch LocalMeetingRepository.StorageError.recoveryConflict {}
        var stale = reopened
        stale.title = "Renamed"; stale.recordingRecovery = nil
        try await repository.save(stale)
        let preserved = try await repository.list()[0]
        precondition(preserved.recordingRecovery == reopened.recordingRecovery)
        print("Recording recovery storage checks passed")
    }
}
