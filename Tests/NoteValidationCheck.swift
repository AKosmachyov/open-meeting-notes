import Foundation
@main struct NoteValidationCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-note-check-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalMeetingRepository(root: root), meetingID = UUID(), audio = UUID(), source = UUID(), segmentID = UUID()
        let segment = TimedTranscriptSegment(id: segmentID, text: "Alex will prepare the report by Friday.", originalRange: .init(start: 1, end: 3), language: "en", sourceID: source)
        let transcript = TranscriptRevision(id: UUID(), sourceAudioRevisionID: audio, originalRange: nil, text: segment.text, segments: [segment])
        let meeting = Meeting(id: meetingID, title: "Fixture", createdAt: .now, audio: [.init(id: source, kind: "microphone", chunks: [.init(id: UUID(), relativePath: "fixture.caf", originalRange: .init(start: 0, end: 10))])], audioRevisionID: audio, transcriptRevisions: [transcript])
        try await store.save(meeting)
        let request = try NoteValidation.request(meeting: meeting)
        let selection = AudioRange(start: 0, end: 2282.3402801831235)
        var trimmed = meeting
        trimmed.activeRange = selection
        trimmed.transcriptRevisions[0].originalRange = selection
        trimmed.transcriptRevisions[0].segments = [segment,
            .init(id: UUID(), text: "First source", originalRange: .init(start: 2277.287227125, end: 2282.340789625),
                  language: "en", isTimingUncertain: true),
            .init(id: UUID(), text: "Second source", originalRange: .init(start: 2276.1826916669997, end: 2282.340754167),
                  language: "en", isTimingUncertain: true)
        ]
        let trimmedRequest = try NoteValidation.request(meeting: trimmed)
        precondition(trimmedRequest.segments.count == 3 && trimmedRequest.segments[0].originalRange == segment.originalRange)
        precondition(trimmedRequest.segments.suffix(2).allSatisfy { $0.originalRange == nil })
        trimmed.activeRange = .init(start: 4, end: 8)
        let retrimmedRequest = try NoteValidation.request(meeting: trimmed)
        precondition(retrimmedRequest == trimmedRequest)
        let evidence = NoteEvidenceReference(segmentID: segmentID, quote: "Alex will prepare the report by Friday.")
        let valid = NoteDraft(summary: [.init(text: "A report is planned.", evidence: [evidence])], decisions: [], actions: [.init(text: "Prepare report", owner: "Alex", dueDate: "Friday", evidence: [evidence])])
        try NoteValidation.validate(valid, request: request)
        for invalid in [
            NoteDraft(summary: [.init(text: "X", evidence: [.init(segmentID: UUID(), quote: "Alex")])], decisions: [], actions: []),
            NoteDraft(summary: [.init(text: "X", evidence: [.init(segmentID: segmentID, quote: "fabricated")])], decisions: [], actions: []),
            NoteDraft(summary: [], decisions: [], actions: [.init(text: "X", owner: "Mallory", dueDate: nil, evidence: [evidence])]),
            NoteDraft(summary: [], decisions: [], actions: [.init(text: "X", owner: nil, dueDate: "Monday", evidence: [evidence])])
        ] {
            do { try NoteValidation.validate(invalid, request: request); fatalError("ungrounded output accepted") } catch NoteGenerationError.invalidResponse {}
        }
        func job(_ id: UUID) -> NoteGenerationJob { .init(id: id, transcriptRevisionID: transcript.id,
            providerID: UUID(), providerName: "Fixture", model: "test", destination: URL(string: "https://example.test/v1")!, state: .queued) }
        let first = UUID(); try await store.enqueueNote(meetingID: meetingID, job: job(first)); try await store.startNote(meetingID: meetingID, jobID: first)
        _ = try await store.setAudioSelection(meetingID: meetingID, expectedSelectionID: nil, expectedAudioID: audio, range: .init(start: 4, end: 8))
        try await store.completeNote(meetingID: meetingID, jobID: first, draft: valid)
        let second = UUID(); try await store.enqueueNote(meetingID: meetingID, job: job(second)); try await store.startNote(meetingID: meetingID, jobID: second)
        _ = try await store.editTranscript(meetingID: meetingID, expectedRevisionID: transcript.id, edit: .segments([.init(segmentID: segmentID, text: "Changed")]))
        do { try await store.completeNote(meetingID: meetingID, jobID: second, draft: valid); fatalError("stale notes accepted") } catch ProcessingError.invalidTransition {}
        let reopened = try await LocalMeetingRepository(root: root).list().first!
        precondition(reopened.generatedNoteRevisions?.count == 1 && reopened.generatedNoteRevisions?.last?.draft == valid && reopened.noteGenerationJobs?.last?.state == .cancelled)
        print("Note evidence and revision-fencing checks passed")
    }
}
