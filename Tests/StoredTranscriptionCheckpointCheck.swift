import Foundation

@main struct StoredTranscriptionCheckpointCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-checkpoint-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalMeetingRepository(root: root), id = UUID(), revision = UUID(), source = UUID(), jobID = UUID()
        let range = AudioRange(start: 0, end: 10)
        let audio = AudioSource(id: source, kind: "microphone", chunks: [AudioChunk(id: UUID(), relativePath: "fixture.caf", originalRange: range)])
        let prior = TranscriptRevision(id: UUID(), sourceAudioRevisionID: revision, originalRange: range, text: "previous")
        try await store.save(Meeting(id: id, title: "fixture", createdAt: .now, audio: [audio], audioRevisionID: revision, activeRange: range, transcriptRevisions: [prior]))
        try await store.enqueue(meetingID: id, job: ProcessingJob(id: jobID, state: .queued, inputRevisionID: revision))
        try await store.start(meetingID: id, jobID: jobID)
        let first = TimedTranscriptSegment(id: UUID(), text: "First sentence.", originalRange: .init(start: 1, end: 2), language: "en-US", sourceID: source)
        func checkpoint(_ segments: [TimedTranscriptSegment], at time: Double, engine: String = "apple") -> StoredTranscriptionCheckpoint {
            .init(audioRevisionID: revision, transcriptRevisionID: prior.id, activeRange: range, engineID: engine, engineVersion: "1", languageIdentifiers: ["ru-RU", "en-US"], requireLanguageRestriction: false, positions: [.init(sourceID: source, originalTime: time)], finalizedSegments: segments)
        }
        let one = checkpoint([first], at: 2)
        try await store.saveTranscriptionCheckpoint(meetingID: id, jobID: jobID, checkpoint: one)
        let reopened = try await LocalMeetingRepository(root: root).list()[0]
        precondition(reopened.jobs[0].resumeCheckpoint == one && reopened.transcriptRevisions == [prior])
        do { try await store.saveTranscriptionCheckpoint(meetingID: id, jobID: jobID, checkpoint: checkpoint([], at: 3)); fatalError("discarded segment") } catch ProcessingError.invalidProgress {}
        do { try await store.saveTranscriptionCheckpoint(meetingID: id, jobID: jobID, checkpoint: checkpoint([first], at: 2, engine: "other")); fatalError("changed engine") } catch ProcessingError.invalidProgress {}
        do { try await store.saveTranscriptionCheckpoint(meetingID: id, jobID: jobID, checkpoint: checkpoint([first], at: 11)); fatalError("past audio") } catch ProcessingError.invalidProgress {}
        let second = TimedTranscriptSegment(id: UUID(), text: "Second.", originalRange: .init(start: 3, end: 4), language: "en-US", sourceID: source)
        let two = checkpoint([first, second], at: 4)
        try await store.saveTranscriptionCheckpoint(meetingID: id, jobID: jobID, checkpoint: two)
        try await store.cancel(meetingID: id, jobID: jobID)
        do { try await store.saveTranscriptionCheckpoint(meetingID: id, jobID: jobID, checkpoint: two); fatalError("cancelled worker wrote") } catch ProcessingError.invalidTransition {}
        let final = try await store.list()[0]
        precondition(final.jobs[0].resumeCheckpoint == two && final.transcriptRevisions == [prior])
        print("Stored transcription checkpoint checks passed")
    }
}
