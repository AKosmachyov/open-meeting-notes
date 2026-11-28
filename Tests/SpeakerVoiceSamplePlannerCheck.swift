import Foundation
@main struct SpeakerVoiceSamplePlannerCheck {
    static func main() throws {
        let source = UUID(), audio = UUID(), a = UUID(), b = UUID()
        let turns = [SpeakerTurn(id: UUID(), sourceID: source, speakerID: a, originalRange: .init(start: 0, end: 12)),
                     SpeakerTurn(id: UUID(), sourceID: source, speakerID: b, originalRange: .init(start: 4, end: 8)),
                     SpeakerTurn(id: UUID(), sourceID: source, speakerID: nil, originalRange: .init(start: 9, end: 10))]
        let diarization = DiarizationRevision(id: UUID(), sourceAudioRevisionID: audio, originalRange: nil, provenance: .init(modelID: "m", modelVersion: "v", runtimeVersion: "r"), turns: turns)
        let meeting = Meeting(id: UUID(), title: "fixture", createdAt: .now, audio: [.init(id: source, kind: "application", chunks: [.init(id: UUID(), relativePath: "owned.wav", originalRange: .init(start: 0, end: 12))])], audioRevisionID: audio)
        var snapshot = SpeakerCorrectionPolicy.initial(diarization, transcriptID: nil)
        let first = try SpeakerVoiceSamplePlanner.sample(meeting: meeting, diarization: diarization, corrections: snapshot, speakerID: a)
        precondition(first.sampleRange == .init(start: 0, end: 4))
        try SpeakerCorrectionPolicy.apply(.reassign(turnID: turns[1].id, speakerID: a), to: &snapshot, diarization: diarization, participants: [])
        let reassigned = try SpeakerVoiceSamplePlanner.sample(meeting: meeting, diarization: diarization, corrections: snapshot, speakerID: a)
        precondition(reassigned.sampleRange == .init(start: 0, end: 9))
        var trimmed = meeting; trimmed.activeRange = .init(start: 2, end: 6)
        let selected = try SpeakerVoiceSamplePlanner.sample(meeting: trimmed, diarization: diarization, corrections: snapshot, speakerID: a)
        precondition(selected.sampleRange == .init(start: 2, end: 6))
        do { _ = try SpeakerVoiceSamplePlanner.sample(meeting: meeting, diarization: diarization, corrections: snapshot, speakerID: UUID()); fatalError("unknown speaker accepted") } catch SpeakerIdentityError.staleInput {}
        print("Speaker voice sample planning checks passed")
    }
}
