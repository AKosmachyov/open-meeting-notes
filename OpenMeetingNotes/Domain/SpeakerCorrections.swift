import Foundation

/// A user-authored snapshot, separate from the inferred diarization output.
nonisolated struct SpeakerLabel: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let sourceID: UUID
    var confirmedName: String?
    var confirmedParticipantID: UUID? = nil
}
nonisolated struct SpeakerAssignment: Codable, Equatable, Sendable {
    let turnID: UUID
    var speakerID: UUID?
}
nonisolated struct SpeakerCorrectionRevision: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let diarizationRevisionID: UUID
    let transcriptRevisionID: UUID?
    let parentRevisionID: UUID?
    let createdAt: Date
    var audioSelectionRevisionID: UUID? = nil
    var labels: [SpeakerLabel]
    var assignments: [SpeakerAssignment]
}
nonisolated enum SpeakerCorrection: Equatable, Sendable {
    case name(speakerID: UUID, name: String?)
    case merge(from: UUID, into: UUID)
    case reassign(turnID: UUID, speakerID: UUID?)
    case add(speakerID: UUID, sourceID: UUID)
    case addAndReassign(turnID: UUID, speakerID: UUID)
    case confirmReview
    case confirmParticipant(speakerID: UUID, participantID: UUID)
}
nonisolated enum SpeakerCorrectionError: Error, Equatable { case staleRevision, invalidCorrection, missingDiarization }
protocol SpeakerCorrectionStore: Sendable {
    func correctSpeakers(meetingID: UUID, diarizationRevisionID: UUID, expectedRevisionID: UUID?, correction: SpeakerCorrection) async throws -> UUID
}

nonisolated enum SpeakerCorrectionPolicy {
    static func initial(_ diarization: DiarizationRevision, transcriptID: UUID?) -> SpeakerCorrectionRevision {
        var labels: [SpeakerLabel] = []
        for turn in diarization.turns {
            if let id = turn.speakerID, !labels.contains(where: { $0.id == id }) {
                labels.append(.init(id: id, sourceID: turn.sourceID, confirmedName: nil))
            }
        }
        return .init(id: UUID(), diarizationRevisionID: diarization.id, transcriptRevisionID: transcriptID,
                     parentRevisionID: nil, createdAt: .now, labels: labels,
                     assignments: diarization.turns.map { .init(turnID: $0.id, speakerID: $0.speakerID) })
    }
    static func apply(_ correction: SpeakerCorrection, to snapshot: inout SpeakerCorrectionRevision,
                      diarization: DiarizationRevision, participants: [Participant]) throws {
        switch correction {
        case let .name(id, name):
            guard let index = snapshot.labels.firstIndex(where: { $0.id == id }) else { throw SpeakerCorrectionError.invalidCorrection }
            let clean = name?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard clean == nil || (!clean!.isEmpty && clean!.count <= 200) else { throw SpeakerCorrectionError.invalidCorrection }
            snapshot.labels[index].confirmedName = clean
            snapshot.labels[index].confirmedParticipantID = nil
        case let .merge(from, into):
            guard from != into, let old = snapshot.labels.first(where: { $0.id == from }),
                  let target = snapshot.labels.first(where: { $0.id == into }), old.sourceID == target.sourceID else { throw SpeakerCorrectionError.invalidCorrection }
            for i in snapshot.assignments.indices where snapshot.assignments[i].speakerID == from { snapshot.assignments[i].speakerID = into }
            snapshot.labels.removeAll { $0.id == from }
        case let .reassign(turnID, id):
            guard let turn = diarization.turns.first(where: { $0.id == turnID }), let index = snapshot.assignments.firstIndex(where: { $0.turnID == turnID }),
                  id == nil || snapshot.labels.contains(where: { $0.id == id && $0.sourceID == turn.sourceID }) else { throw SpeakerCorrectionError.invalidCorrection }
            snapshot.assignments[index].speakerID = id
        case let .add(id, sourceID):
            guard !snapshot.labels.contains(where: { $0.id == id }), diarization.turns.contains(where: { $0.sourceID == sourceID }) else { throw SpeakerCorrectionError.invalidCorrection }
            snapshot.labels.append(.init(id: id, sourceID: sourceID, confirmedName: nil))
        case let .addAndReassign(turnID, id):
            guard !snapshot.labels.contains(where: { $0.id == id }), let turn = diarization.turns.first(where: { $0.id == turnID }),
                  let index = snapshot.assignments.firstIndex(where: { $0.turnID == turnID }) else { throw SpeakerCorrectionError.invalidCorrection }
            snapshot.labels.append(.init(id: id, sourceID: turn.sourceID, confirmedName: nil))
            snapshot.assignments[index].speakerID = id
        case .confirmReview:
            break
        case let .confirmParticipant(speakerID, participantID):
            guard let index = snapshot.labels.firstIndex(where: { $0.id == speakerID }),
                  let participant = participants.first(where: { $0.id == participantID }) else { throw SpeakerCorrectionError.invalidCorrection }
            snapshot.labels[index].confirmedName = participant.name
            snapshot.labels[index].confirmedParticipantID = participant.id
        }
    }
}
