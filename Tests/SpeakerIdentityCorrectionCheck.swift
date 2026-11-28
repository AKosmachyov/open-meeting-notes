import Foundation

actor CorrectionFixtureEmbedding: SpeakerFileEmbedding {
    nonisolated let space = SpeakerEmbeddingSpace(modelID: "fixture", modelVersion: "1", runtimeVersion: "1", dimension: 2)
    func embed(sample: SpeakerVoiceSample) -> [Float] { [1, 0] }
}
@main struct SpeakerIdentityCorrectionCheck {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-identity-correction-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let meetings = LocalMeetingRepository(root: root), profiles = LocalSpeakerEnrollmentStore(root: root)
        let service = SpeakerIdentityService(meetings: meetings, profiles: profiles, registry: SpeakerIdentityWorkRegistry(), engine: CorrectionFixtureEmbedding())
        let seriesID = UUID(), person = Participant(id: UUID(), name: "Alex")
        try await meetings.saveSeries(.init(id: seriesID, title: "fixture", participants: [person]))
        let source = UUID(), speaker = UUID(), otherSpeaker = UUID(), firstTurn = UUID(), secondTurn = UUID(), audio = UUID(), revision = UUID()
        let diarization = DiarizationRevision(id: revision, sourceAudioRevisionID: audio, originalRange: nil,
            provenance: .init(modelID: "fixture", modelVersion: "1", runtimeVersion: "1"), turns: [
                .init(id: firstTurn, sourceID: source, speakerID: speaker, originalRange: .init(start: 0, end: 3)),
                .init(id: secondTurn, sourceID: source, speakerID: otherSpeaker, originalRange: .init(start: 4, end: 7))])
        let audioSource = AudioSource(id: source, kind: "microphone", chunks: [.init(id: UUID(), relativePath: "fixture.caf", originalRange: .init(start: 0, end: 7))])
        let enrolledMeeting = UUID()
        try await meetings.save(.init(id: enrolledMeeting, title: "enrollment", createdAt: .now, audio: [audioSource], audioRevisionID: audio,
                                      diarizationRevisions: [diarization], seriesID: seriesID, participants: [person]))
        var correction = try await meetings.correctSpeakers(meetingID: enrolledMeeting, diarizationRevisionID: revision, expectedRevisionID: nil,
                                                            correction: .confirmParticipant(speakerID: speaker, participantID: person.id))
        try await service.enroll(meetingID: enrolledMeeting, speakerID: speaker, participantID: person.id)
        let probeID = UUID(), probeAudio = UUID(), probeSource = UUID(), probeSpeaker = UUID()
        let probeDiarization = DiarizationRevision(id: UUID(), sourceAudioRevisionID: probeAudio, originalRange: nil,
            provenance: diarization.provenance, turns: [.init(id: UUID(), sourceID: probeSource, speakerID: probeSpeaker, originalRange: .init(start: 0, end: 3))])
        try await meetings.save(.init(id: probeID, title: "probe", createdAt: .now,
            audio: [.init(id: probeSource, kind: "microphone", chunks: [.init(id: UUID(), relativePath: "probe.caf", originalRange: .init(start: 0, end: 3))])],
            audioRevisionID: probeAudio, diarizationRevisions: [probeDiarization], seriesID: seriesID, participants: [person]))
        let initial = try await service.suggestions(meetingID: probeID, speakerID: probeSpeaker)
        precondition(initial.map(\.participantID) == [person.id])
        try await meetings.saveSeries(.init(id: seriesID, title: "fixture", participants: [.init(id: person.id, name: "Alexander")]))
        let afterRename = try await service.suggestions(meetingID: probeID, speakerID: probeSpeaker)
        precondition(afterRename.map(\.participantID) == [person.id], "renaming a participant lost their profile")
        correction = try await meetings.correctSpeakers(meetingID: enrolledMeeting, diarizationRevisionID: revision, expectedRevisionID: correction,
                                                        correction: .name(speakerID: otherSpeaker, name: "Other"))
        let unchanged = try await service.suggestions(meetingID: probeID, speakerID: probeSpeaker)
        precondition(unchanged.map(\.participantID) == [person.id], "unrelated correction invalidated the profile")
        _ = try await meetings.correctSpeakers(meetingID: enrolledMeeting, diarizationRevisionID: revision, expectedRevisionID: correction,
                                               correction: .reassign(turnID: firstTurn, speakerID: nil))
        let invalidated = try await service.suggestions(meetingID: probeID, speakerID: probeSpeaker)
        precondition(invalidated.isEmpty, "changed enrollment sample remained eligible")
        print("Speaker identity correction isolation checks passed")
    }
}
