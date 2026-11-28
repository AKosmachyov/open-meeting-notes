import Foundation
@main struct TranscriptEditingCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-edit-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalMeetingRepository(root: root), id = UUID(), audioID = UUID(), source = UUID()
        let a = TimedTranscriptSegment(id: UUID(), text: "First.", originalRange: .init(start: 0, end: 1), language: "en", sourceID: source)
        let b = TimedTranscriptSegment(id: UUID(), text: "Second.", originalRange: .init(start: 1, end: 2), language: "en", sourceID: source)
        let original = TranscriptRevision(id: UUID(), sourceAudioRevisionID: audioID, originalRange: nil, text: "First. Second.", segments: [a, b])
        let note = GeneratedNotes(id: UUID(), transcriptRevisionID: original.id, text: "keep")
        try await store.save(Meeting(id: id, title: "fixture", createdAt: .now, audioRevisionID: audioID, transcriptRevisions: [original], notes: [note]))
        let changes: TranscriptEdit = .segments([.init(segmentID: a.id, text: a.text), .init(segmentID: b.id, text: "Corrected.")])
        let revisedID = try await store.editTranscript(meetingID: id, expectedRevisionID: original.id, edit: changes)
        let reopened = LocalMeetingRepository(root: root), saved = try await reopened.list()[0]
        precondition(saved.transcriptRevisions.count == 2 && saved.transcriptRevisions.first == original)
        let revision = saved.transcriptRevisions.last!
        precondition(revision.id == revisedID && revision.parentRevisionID == original.id && revision.origin == .manual && revision.text == "First. Corrected.")
        precondition(revision.segments![0] == a && revision.segments![1].isTimingUncertain == true && revision.segments![1].originalRange == b.originalRange)
        precondition(saved.notes[0].text == "keep" && saved.notes[0].isStale == true)
        do { _ = try await reopened.editTranscript(meetingID: id, expectedRevisionID: original.id, edit: changes); fatalError("stale edit accepted") } catch TranscriptEditingError.staleRevision {}
        do { _ = try await reopened.editTranscript(meetingID: id, expectedRevisionID: revisedID, edit: .wholeText("wrong")); fatalError("invalid edit accepted") } catch TranscriptEditingError.invalidEdit {}
        let unchanged = try await reopened.editTranscript(meetingID: id, expectedRevisionID: revisedID, edit: changes)
        let unchangedMeeting = try await reopened.list()[0]
        precondition(unchanged == revisedID && unchangedMeeting.transcriptRevisions.count == 2)
        // Successful reprocessing activates automatically and retains the edit;
        // an aborted replacement cannot delete it.
        let job = UUID(); try await reopened.enqueue(meetingID: id, job: .init(id: job, state: .queued, inputRevisionID: audioID))
        try await reopened.start(meetingID: id, jobID: job)
        try await reopened.cancel(meetingID: id, jobID: job)
        let cancelled = try await reopened.list()[0]
        precondition(cancelled.transcriptRevisions.last?.id == revisedID)
        let next = UUID(); try await reopened.enqueue(meetingID: id, job: .init(id: next, state: .queued, inputRevisionID: audioID))
        try await reopened.start(meetingID: id, jobID: next)
        let output = TranscriptRevision(id: UUID(), sourceAudioRevisionID: audioID, originalRange: nil, text: "new")
        try await reopened.completeTranscript(meetingID: id, jobID: next, revision: output)
        let after = try await reopened.list()[0]
        precondition(after.transcriptRevisions.last == output && after.transcriptRevisions.contains(revision))
        let failedJob = UUID(); try await reopened.enqueue(meetingID: id, job: .init(id: failedJob, state: .queued, inputRevisionID: audioID))
        try await reopened.start(meetingID: id, jobID: failedJob)
        try await reopened.fail(meetingID: id, jobID: failedJob, failure: .unknown)
        let failedMeeting = try await reopened.list().first { $0.id == id }!
        precondition(failedMeeting.transcriptRevisions.last == output && failedMeeting.transcriptRevisions.contains(revision))
        let racingJob = UUID(); try await reopened.enqueue(meetingID: id, job: .init(id: racingJob, state: .queued, inputRevisionID: audioID))
        try await reopened.start(meetingID: id, jobID: racingJob)
        let duringID = try await reopened.editTranscript(meetingID: id, expectedRevisionID: output.id, edit: .wholeText("edit during processing"))
        let replacement = TranscriptRevision(id: UUID(), sourceAudioRevisionID: audioID, originalRange: nil, text: "automatic")
        try await reopened.completeTranscript(meetingID: id, jobID: racingJob, revision: replacement)
        let concurrent = try await reopened.list().first { $0.id == id }!
        precondition(concurrent.transcriptRevisions.last == replacement && concurrent.transcriptRevisions.contains(where: { $0.id == duringID && $0.text == "edit during processing" }))
        let legacyID = UUID()
        let legacy = TranscriptRevision(id: UUID(), sourceAudioRevisionID: audioID, originalRange: nil, text: "Legacy text")
        try await reopened.save(Meeting(id: legacyID, title: "legacy", createdAt: .now, audioRevisionID: audioID, transcriptRevisions: [legacy]))
        let legacyEdit = try await reopened.editTranscript(meetingID: legacyID, expectedRevisionID: legacy.id, edit: .wholeText("Legacy corrected"))
        let savedLegacy = try await reopened.list().first { $0.id == legacyID }!
        precondition(savedLegacy.transcriptRevisions.last?.id == legacyEdit && savedLegacy.transcriptRevisions.last?.parentRevisionID == legacy.id)
        let racedID = UUID()
        try await reopened.save(Meeting(id: racedID, title: "race", createdAt: .now, audioRevisionID: audioID, transcriptRevisions: [legacy]))
        let accepted = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for value in ["one", "two"] {
                group.addTask {
                    do { _ = try await reopened.editTranscript(meetingID: racedID, expectedRevisionID: legacy.id, edit: .wholeText(value)); return true }
                    catch { return false }
                }
            }
            var count = 0
            for await success in group { if success { count += 1 } }
            return count
        }
        precondition(accepted == 1)
        print("Transcript editing checks passed")
    }
}
