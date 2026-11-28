import Foundation
@main struct NoteEditingCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-note-edit-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalMeetingRepository(root: root), meeting = UUID(), audio = UUID(), segmentID = UUID()
        let segment = TimedTranscriptSegment(id: segmentID, text: "Alex will call Friday.", originalRange: .init(start: 1, end: 2), language: nil)
        let transcript = TranscriptRevision(id: UUID(), sourceAudioRevisionID: audio, originalRange: nil, text: segment.text, segments: [segment])
        try await store.save(.init(id: meeting, title: "fixture", createdAt: .now, audioRevisionID: audio, transcriptRevisions: [transcript]))
        let evidence = [NoteEvidenceReference(segmentID: segmentID, quote: segment.text)]
        var draft = NoteDraft(summary: [.init(text: "A call is planned.", evidence: evidence)], decisions: [], actions: [.init(text: "Call", owner: "Alex", dueDate: "Friday", evidence: evidence)])
        draft.reportedCostUSD = 0.05
        func job(_ id: UUID) -> NoteGenerationJob { .init(id: id, transcriptRevisionID: transcript.id, providerID: UUID(), providerName: "Mock", model: "fixture", destination: URL(string: "https://example.test/v1")!, state: .queued) }
        let first = UUID(); try await store.enqueueNote(meetingID: meeting, job: job(first)); try await store.startNote(meetingID: meeting, jobID: first); try await store.completeNote(meetingID: meeting, jobID: first, draft: draft)
        let initial = try await store.list().first!.generatedNoteRevisions!.last!
        let completedID = try await store.editGeneratedNote(meetingID: meeting, expectedRevisionID: initial.id, edit: .setActionCompleted(index: 0, completed: true))
        let completed = try await store.list().first!.generatedNoteRevisions!.last!
        precondition(completed.id == completedID && completed.draft.actions[0].isCompleted == true)
        precondition(completed.draft.reportedCostUSD == 0.05)
        let editedDraft = NoteDraft(summary: [.init(text: "Edited by user.", evidence: evidence)], decisions: [], actions: completed.draft.actions)
        let editID = try await store.editGeneratedNote(meetingID: meeting, expectedRevisionID: completedID, edit: .replaceDraft(editedDraft))
        let reopened = try await LocalMeetingRepository(root: root).list().first!
        precondition(reopened.generatedNoteRevisions?.last?.id == editID && reopened.generatedNoteRevisions?.last?.draft.actions[0].isCompleted == true)
        precondition(reopened.generatedNoteRevisions?.last?.draft.reportedCostUSD == 0.05)
        precondition(reopened.generatedNoteRevisions?.last?.draft.clipboardText ==
            "Summary\n\nEdited by user.\n\nAction Items\n\n- [x] Call\n  Owner: Alex\n  Due: Friday")
        let bad = NoteDraft(summary: editedDraft.summary, decisions: [], actions: [.init(text: "Call", owner: "Unknown person", dueDate: nil, evidence: evidence)])
        do { _ = try await store.editGeneratedNote(meetingID: meeting, expectedRevisionID: editID, edit: .replaceDraft(bad)); fatalError("ungrounded owner saved") } catch NoteEditingError.invalidEdit {}
        let failed = UUID()
        try await store.enqueueNote(meetingID: meeting, job: job(failed))
        try await store.startNote(meetingID: meeting, jobID: failed)
        try await store.failNote(meetingID: meeting, jobID: failed)
        let afterFailure = try await store.list().first!
        precondition(afterFailure.generatedNoteRevisions == reopened.generatedNoteRevisions)
        precondition(afterFailure.generatedNoteRevisions?.count == 1 && afterFailure.noteGenerationJobs?.last?.state == .failed)
        let next = UUID()
        try await store.enqueueNote(meetingID: meeting, job: job(next))
        try await store.startNote(meetingID: meeting, jobID: next)
        try await store.completeNote(meetingID: meeting, jobID: next, draft: draft)
        let current = try await store.list().first!.generatedNoteRevisions!
        precondition(current.count == 1 && current[0].jobID == next && current[0].draft.actions[0].isCompleted == nil)
        do { _ = try await store.editGeneratedNote(meetingID: meeting, expectedRevisionID: editID, edit: .setActionCompleted(index: 0, completed: false)); fatalError("old version overwritten") } catch NoteEditingError.staleRevision {}
        // A speaker change must invalidate existing notes and an in-flight result.
        let source = UUID(), speaker = UUID()
        let diarization = DiarizationRevision(id: UUID(), sourceAudioRevisionID: audio, originalRange: nil,
            provenance: .init(modelID: "fixture", modelVersion: "1", runtimeVersion: "1"),
            turns: [.init(id: UUID(), sourceID: source, speakerID: speaker, originalRange: .init(start: 0, end: 2))])
        let speakerMeeting = UUID()
        try await store.save(.init(id: speakerMeeting, title: "speaker fixture", createdAt: .now, audioRevisionID: audio,
                                  transcriptRevisions: [transcript], diarizationRevisions: [diarization]))
        func speakerJob() -> NoteGenerationJob {
            var value = job(UUID()); value.speakerStateID = diarization.id; return value
        }
        let existing = speakerJob(); try await store.enqueueNote(meetingID: speakerMeeting, job: existing)
        try await store.startNote(meetingID: speakerMeeting, jobID: existing.id)
        try await store.completeNote(meetingID: speakerMeeting, jobID: existing.id, draft: draft)
        let prior = try await store.list().first(where: { $0.id == speakerMeeting })!.generatedNoteRevisions!.last!
        let pending = speakerJob(); try await store.enqueueNote(meetingID: speakerMeeting, job: pending)
        try await store.startNote(meetingID: speakerMeeting, jobID: pending.id)
        _ = try await store.correctSpeakers(meetingID: speakerMeeting, diarizationRevisionID: diarization.id, expectedRevisionID: nil, correction: .name(speakerID: speaker, name: "Alex"))
        let changed = try await store.list().first(where: { $0.id == speakerMeeting })!
        precondition(prior.speakerStateID != NoteValidation.speakerStateID(meeting: changed))
        do { _ = try await store.editGeneratedNote(meetingID: speakerMeeting, expectedRevisionID: prior.id, edit: .setActionCompleted(index: 0, completed: true)); fatalError("stale speaker notes edited") } catch NoteEditingError.staleRevision {}
        do { try await store.completeNote(meetingID: speakerMeeting, jobID: pending.id, draft: draft); fatalError("stale speaker notes published") } catch ProcessingError.staleInput {}
        print("Note editing, completion and regeneration checks passed")
    }
}
