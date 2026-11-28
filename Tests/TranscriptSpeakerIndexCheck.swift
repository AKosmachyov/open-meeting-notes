import Foundation

@main struct TranscriptSpeakerIndexCheck {
    static func main() {
        let audioID = UUID(), mic = UUID(), speakerA = UUID(), speakerB = UUID()
        let first = SpeakerTurn(id: UUID(), sourceID: mic, speakerID: speakerA, originalRange: .init(start: 0, end: 10))
        let second = SpeakerTurn(id: UUID(), sourceID: mic, speakerID: speakerB, originalRange: .init(start: 5, end: 7))
        let revision = DiarizationRevision(id: UUID(), sourceAudioRevisionID: audioID, originalRange: nil,
            provenance: .init(modelID: "test", modelVersion: "1", runtimeVersion: "1"), turns: [first, second])
        let correction = SpeakerCorrectionRevision(id: UUID(), diarizationRevisionID: revision.id, transcriptRevisionID: nil,
            parentRevisionID: nil, createdAt: .now, labels: [.init(id: speakerB, sourceID: mic, confirmedName: "Alex")],
            assignments: [.init(turnID: first.id, speakerID: nil), .init(turnID: second.id, speakerID: speakerB)])
        let source = AudioSource(id: mic, kind: "microphone", chunks: [])
        let index = TranscriptSpeakerIndex(revision: revision, audioID: audioID, corrections: [correction], audio: [source])
        func row(_ start: Double, _ end: Double, label: String? = nil) -> TimedTranscriptSegment {
            .init(id: UUID(), text: "text", originalRange: .init(start: start, end: end), language: nil, sourceID: mic, unverifiedSpeakerLabel: label)
        }
        precondition(index.label(for: row(5, 7)) == "Alex") // Equal overlap chooses the later turn.
        precondition(index.label(for: row(7, 9)) == "Unknown speaker")
        precondition(index.label(for: row(20, 21)) == "Mic")
        precondition(index.label(for: row(5, 7, label: "Imported")) == "Imported")
        let stale = TranscriptSpeakerIndex(revision: revision, audioID: UUID(), corrections: [correction], audio: [source])
        precondition(stale.label(for: row(5, 7)) == "Mic")
        print("Transcript speaker index check passed")
    }
}
