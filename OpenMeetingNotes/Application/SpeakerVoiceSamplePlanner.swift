import Foundation

nonisolated struct SpeakerVoiceSample: Equatable, Sendable {
    let sourceID: UUID
    let relativePath: String
    let chunkRange: AudioRange
    let sampleRange: AudioRange
}
protocol SpeakerFileEmbedding: Sendable {
    var space: SpeakerEmbeddingSpace { get }
    func embed(sample: SpeakerVoiceSample) async throws -> [Float]
}
/// Enrollment and comparison use only an unambiguous, contiguous single-source
/// turn. Overlapping unknown or differently assigned voices are removed.
nonisolated enum SpeakerVoiceSamplePlanner {
    static func sample(meeting: Meeting, diarization: DiarizationRevision, corrections: SpeakerCorrectionRevision,
                       reference: MeetingSpeakerReference) throws -> SpeakerVoiceSample {
        if let speakerID = reference.speakerID, reference.diarizationID == diarization.id {
            return try sample(meeting: meeting, diarization: diarization, corrections: corrections, speakerID: speakerID)
        }
        // Legacy transcript renames may cover several inferred clusters. Only
        // sample explicitly named speech, still excluding model-detected overlap.
        let resolver = TranscriptSpeakerIndex(meeting: meeting)
        let inferred = TranscriptSpeakerIndex(revision: diarization, audioID: meeting.audioRevisionID,
                                              corrections: [corrections], audio: meeting.audio)
        var choices: [SpeakerVoiceSample] = []
        for segment in meeting.transcriptRevisions.last?.segments ?? [] where resolver.reference(for: segment) == reference {
            guard let range = segment.originalRange, segment.isTimingUncertain != true,
                  let speakerID = inferred.reference(for: segment).speakerID else { continue }
            var selected = meeting
            let active = meeting.activeRange ?? range
            let start = max(active.start, range.start), end = min(active.end, range.end)
            guard end - start >= 2 else { continue }
            selected.activeRange = .init(start: start, end: end)
            if let choice = try? sample(meeting: selected, diarization: diarization, corrections: corrections, speakerID: speakerID) {
                choices.append(choice)
            }
        }
        guard let best = choices.max(by: { $0.sampleRange.end - $0.sampleRange.start < $1.sampleRange.end - $1.sampleRange.start }) else {
            throw SpeakerIdentityError.invalidEnrollment
        }
        return best
    }

    static func sample(meeting: Meeting, diarization: DiarizationRevision, corrections: SpeakerCorrectionRevision, speakerID: UUID) throws -> SpeakerVoiceSample {
        guard meeting.audioRevisionID == diarization.sourceAudioRevisionID, corrections.diarizationRevisionID == diarization.id,
              let label = corrections.labels.first(where: { $0.id == speakerID }),
              let source = meeting.audio.first(where: { $0.id == label.sourceID }) else { throw SpeakerIdentityError.staleInput }
        guard Set(corrections.assignments.map(\.turnID)).count == corrections.assignments.count,
              Set(corrections.assignments.map(\.turnID)) == Set(diarization.turns.map(\.id)) else { throw SpeakerIdentityError.staleInput }
        let assigned = Dictionary(uniqueKeysWithValues: corrections.assignments.map { ($0.turnID, $0.speakerID) })
        var choices: [SpeakerVoiceSample] = []
        for turn in diarization.turns where turn.sourceID == label.sourceID && assigned[turn.id] == speakerID {
            for chunk in source.chunks {
                let active = meeting.activeRange ?? chunk.originalRange
                let a = max(turn.originalRange.start, chunk.originalRange.start, active.start)
                let b = min(turn.originalRange.end, chunk.originalRange.end, active.end)
                guard b - a >= 2 else { continue }
                var fragments = [AudioRange(start: a, end: b)]
                for other in diarization.turns where other.id != turn.id && other.sourceID == label.sourceID && assigned[other.id] != speakerID {
                    fragments = fragments.flatMap { range in
                        let x = max(range.start, other.originalRange.start), y = min(range.end, other.originalRange.end)
                        guard y > x else { return [range] }
                        var pieces: [AudioRange] = []
                        if x > range.start { pieces.append(.init(start: range.start, end: x)) }
                        if y < range.end { pieces.append(.init(start: y, end: range.end)) }
                        return pieces
                    }
                }
                for range in fragments where range.end - range.start >= 2 {
                    choices.append(.init(sourceID: label.sourceID, relativePath: chunk.relativePath, chunkRange: chunk.originalRange,
                                         sampleRange: .init(start: range.start, end: min(range.end, range.start + 10))))
                }
            }
        }
        guard let best = choices.max(by: { $0.sampleRange.end - $0.sampleRange.start < $1.sampleRange.end - $1.sampleRange.start }) else { throw SpeakerIdentityError.invalidEnrollment }
        return best
    }
}
