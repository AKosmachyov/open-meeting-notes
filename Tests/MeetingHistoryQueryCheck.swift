import Foundation

@main struct MeetingHistoryQueryCheck {
    static func main() {
        let date = Date(timeIntervalSince1970: 1_000)
        let ready = Meeting(id: UUID(), title: "Planning", createdAt: date)
        let running = Meeting(id: UUID(), title: "Weekly planning", createdAt: date.addingTimeInterval(2),
            recordingSession: RecordingSessionMetadata(state: .recording, activeDuration: 0))
        let failed = Meeting(id: UUID(), title: "Review", createdAt: date.addingTimeInterval(1),
            jobs: [ProcessingJob(id: UUID(), state: .failed, inputRevisionID: nil)])
        let interrupted = Meeting(id: UUID(), title: "Retrospective", createdAt: date,
            recordingRecovery: RecordingRecoveryMetadata(readableChunkIDs: [], unavailable: [], durableEnd: 0))
        let all = [ready, failed, interrupted, running]
        precondition(MeetingHistoryQuery(text: " pLAnning ").apply(to: all).map(\.id) == [running.id, ready.id])
        precondition(MeetingHistoryQuery(status: .failed).apply(to: all).map(\.id) == [failed.id])
        precondition(MeetingHistoryQuery(status: .interrupted).apply(to: all).map(\.id) == [interrupted.id])
        precondition(MeetingHistoryQuery(text: "review", status: .recording).apply(to: all).isEmpty)
        var transcriptOnly = ready
        transcriptOnly.transcriptRevisions = [TranscriptRevision(id: UUID(), sourceAudioRevisionID: nil, originalRange: nil, text: "secretneedle")]
        precondition(MeetingHistoryQuery(text: "secretneedle").apply(to: [transcriptOnly]).isEmpty)
        print("Meeting history query checks passed")
    }
}
