import Foundation
@main struct AudioSelectionCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-selection-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalMeetingRepository(root: root), id = UUID(), audioID = UUID(), source = UUID(), job = UUID(), speakerJob = UUID()
        let sourceAudio = AudioSource(id: source, kind: "application", chunks: [.init(id: UUID(), relativePath: "owned.caf", originalRange: .init(start: 0, end: 20))])
        let transcript = TranscriptRevision(id: UUID(), sourceAudioRevisionID: audioID, originalRange: nil, text: "keep")
        let note = GeneratedNotes(id: UUID(), transcriptRevisionID: transcript.id, text: "keep")
        try await store.save(.init(id: id, title: "fixture", createdAt: .now, audio: [sourceAudio], audioRevisionID: audioID, transcriptRevisions: [transcript], notes: [note]))
        try await store.enqueue(meetingID: id, job: .init(id: job, state: .queued, inputRevisionID: audioID)); try await store.start(meetingID: id, jobID: job)
        let provenance = DiarizationProvenance(modelID: "m", modelVersion: "v", runtimeVersion: "r")
        try await store.enqueueDiarization(meetingID: id, job: .init(id: speakerJob, inputRevisionID: audioID, originalRange: nil, provenance: provenance, state: .queued))
        try await store.startDiarization(meetingID: id, jobID: speakerJob)
        let first = try await store.setAudioSelection(meetingID: id, expectedSelectionID: nil, expectedAudioID: audioID, range: .init(start: 2, end: 18))
        do { _ = try await store.setAudioSelection(meetingID: id, expectedSelectionID: nil, expectedAudioID: audioID, range: nil); fatalError("stale selection accepted") } catch AudioSelectionError.staleSelection {}
        do { _ = try await store.setAudioSelection(meetingID: id, expectedSelectionID: first, expectedAudioID: audioID, range: .init(start: 19, end: 21)); fatalError("out of bounds accepted") } catch AudioSelectionError.invalidRange {}
        let second = try await store.setAudioSelection(meetingID: id, expectedSelectionID: first, expectedAudioID: audioID, range: .init(start: 5, end: 15))
        let restored = try await store.setAudioSelection(meetingID: id, expectedSelectionID: second, expectedAudioID: audioID, range: nil)
        do { try await store.enqueue(meetingID: id, job: .init(id: UUID(), state: .queued, inputRevisionID: audioID)); fatalError("old snapshot enqueued after restore") } catch ProcessingError.staleInput {}
        do { try await store.completeTranscript(meetingID: id, jobID: job, revision: .init(id: UUID(), sourceAudioRevisionID: audioID, originalRange: nil, text: "late")); fatalError("old job survived restore") } catch ProcessingError.invalidTransition {}
        do { try await store.completeDiarization(meetingID: id, jobID: speakerJob, revision: .init(id: UUID(), sourceAudioRevisionID: audioID, originalRange: nil, provenance: provenance, turns: [])); fatalError("old speaker job survived restore") } catch ProcessingError.invalidTransition {}
        let fresh = UUID()
        try await store.enqueue(meetingID: id, job: .init(id: fresh, state: .queued, inputRevisionID: audioID, selectionRevisionID: restored))
        try await store.start(meetingID: id, jobID: fresh)
        try await store.cancel(meetingID: id, jobID: fresh)
        let meeting = try await LocalMeetingRepository(root: root).list().first!
        precondition(meeting.activeRange == nil && meeting.audioSelection?.id == restored && meeting.audio == [sourceAudio] && meeting.audioRevisionID == audioID)
        precondition(meeting.notes[0].isStale == true && meeting.transcriptRevisions == [transcript] && meeting.jobs.last?.state == .cancelled && meeting.diarizationJobs?.last?.state == .cancelled)
        print("Audio selection and restore checks passed")
    }
}
