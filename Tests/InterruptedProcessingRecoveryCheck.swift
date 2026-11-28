import Foundation

@main struct InterruptedProcessingRecoveryCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-recovery-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalMeetingRepository(root: root), revision = UUID(), id = UUID()
        let prior = TranscriptRevision(id: UUID(), sourceAudioRevisionID: revision, originalRange: nil, text: "previous")
        let queued = ProcessingJob(id: UUID(), state: .queued, inputRevisionID: revision)
        let running = ProcessingJob(id: UUID(), state: .running, inputRevisionID: revision, progress: 0.5)
        let complete = ProcessingJob(id: UUID(), state: .completed, inputRevisionID: revision, progress: 1)
        try await store.save(Meeting(id: id, title: "fixture", createdAt: .now, audioRevisionID: revision, transcriptRevisions: [prior], jobs: [queued, running, complete]))
        try await store.recoverInterruptedProcessing()
        try await store.recoverInterruptedProcessing()
        let reopened = try await LocalMeetingRepository(root: root).list()[0]
        precondition(reopened.transcriptRevisions == [prior])
        precondition(reopened.jobs[0].state == .failed && reopened.jobs[0].failure == .interrupted)
        precondition(reopened.jobs[1].state == .failed && reopened.jobs[1].failure == .interrupted && reopened.jobs[1].progress == 0.5)
        precondition(reopened.jobs[2] == complete)
        print("Interrupted processing recovery checks passed")
    }
}
