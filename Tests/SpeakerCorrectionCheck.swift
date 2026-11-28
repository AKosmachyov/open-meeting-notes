import Foundation
@main struct SpeakerCorrectionCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-speaker-corrections-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalMeetingRepository(root: root), meetingID = UUID(), audioID = UUID(), firstSource = UUID(), secondSource = UUID()
        let first = UUID(), second = UUID(), other = UUID(), turn1 = UUID(), turn2 = UUID(), unknown = UUID(), turn3 = UUID()
        let turns: [SpeakerTurn] = [
            .init(id: turn1, sourceID: firstSource, speakerID: first, originalRange: .init(start: 0, end: 2)),
            .init(id: turn2, sourceID: firstSource, speakerID: second, originalRange: .init(start: 1, end: 3)),
            .init(id: unknown, sourceID: firstSource, speakerID: nil, originalRange: .init(start: 3, end: 4)),
            .init(id: turn3, sourceID: secondSource, speakerID: other, originalRange: .init(start: 0, end: 2))]
        let diarization = DiarizationRevision(id: UUID(), sourceAudioRevisionID: audioID, originalRange: nil,
            provenance: .init(modelID: "m", modelVersion: "v", runtimeVersion: "r"), turns: turns)
        let transcript = TranscriptRevision(id: UUID(), sourceAudioRevisionID: audioID, originalRange: nil, text: "original")
        let note = GeneratedNotes(id: UUID(), transcriptRevisionID: transcript.id, text: "notes")
        try await store.save(.init(id: meetingID, title: "Fixture", createdAt: .now, audioRevisionID: audioID,
            transcriptRevisions: [transcript], diarizationRevisions: [diarization], notes: [note]))
        var current: UUID? = nil
        current = try await store.correctSpeakers(meetingID: meetingID, diarizationRevisionID: diarization.id, expectedRevisionID: current, correction: .name(speakerID: first, name: " Alex "))
        do { _ = try await store.correctSpeakers(meetingID: meetingID, diarizationRevisionID: diarization.id, expectedRevisionID: nil, correction: .name(speakerID: first, name: "stale")); fatalError("stale edit accepted") } catch SpeakerCorrectionError.staleRevision {}
        do { _ = try await store.correctSpeakers(meetingID: meetingID, diarizationRevisionID: diarization.id, expectedRevisionID: current, correction: .merge(from: other, into: first)); fatalError("cross-source merge accepted") } catch SpeakerCorrectionError.invalidCorrection {}
        current = try await store.correctSpeakers(meetingID: meetingID, diarizationRevisionID: diarization.id, expectedRevisionID: current, correction: .merge(from: second, into: first))
        current = try await store.correctSpeakers(meetingID: meetingID, diarizationRevisionID: diarization.id, expectedRevisionID: current, correction: .reassign(turnID: unknown, speakerID: first))
        let newSpeaker = UUID()
        current = try await store.correctSpeakers(meetingID: meetingID, diarizationRevisionID: diarization.id, expectedRevisionID: current, correction: .add(speakerID: newSpeaker, sourceID: firstSource))
        current = try await store.correctSpeakers(meetingID: meetingID, diarizationRevisionID: diarization.id, expectedRevisionID: current, correction: .reassign(turnID: turn2, speakerID: newSpeaker))
        let reopened = LocalMeetingRepository(root: root), meeting = try await reopened.list().first!, snapshot = meeting.speakerCorrections!.last!
        precondition(snapshot.id == current && snapshot.transcriptRevisionID == transcript.id && snapshot.labels.first(where: { $0.id == first })?.confirmedName == "Alex")
        precondition(snapshot.labels.first(where: { $0.id == other })?.confirmedName == nil && snapshot.labels.first(where: { $0.id == second }) == nil)
        precondition(snapshot.assignments.first(where: { $0.turnID == turn1 })?.speakerID == first && snapshot.assignments.first(where: { $0.turnID == turn2 })?.speakerID == newSpeaker && snapshot.assignments.first(where: { $0.turnID == unknown })?.speakerID == first)
        precondition(meeting.notes[0].isStale == true && meeting.diarizationRevisions == [diarization] && meeting.speakerCorrections!.count == 5)
        let old = current
        _ = try await store.editTranscript(meetingID: meetingID, expectedRevisionID: transcript.id, edit: .wholeText("changed"))
        current = try await store.correctSpeakers(meetingID: meetingID, diarizationRevisionID: diarization.id, expectedRevisionID: old, correction: .name(speakerID: newSpeaker, name: "Sam"))
        let changed = try await store.list().first!
        precondition(changed.speakerCorrections!.last!.transcriptRevisionID == transcript.id && changed.transcriptRevisions.last!.id != transcript.id)
        _ = try await store.correctSpeakers(meetingID: meetingID, diarizationRevisionID: diarization.id, expectedRevisionID: current, correction: .confirmReview)
        let reviewed = try await store.list().first!
        precondition(reviewed.speakerCorrections!.last!.transcriptRevisionID == reviewed.transcriptRevisions.last!.id)
        print("Speaker correction checks passed")
    }
}
