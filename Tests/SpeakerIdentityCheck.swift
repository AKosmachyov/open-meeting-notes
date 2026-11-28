import Foundation
@main struct SpeakerIdentityCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-identity-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalSpeakerEnrollmentStore(root: root), series = UUID(), participant = UUID(), other = UUID(), meeting = UUID()
        let space = SpeakerEmbeddingSpace(modelID: "model", modelVersion: "1", runtimeVersion: "coreml-1", dimension: 3)
        func enrollment(_ person: UUID, _ vector: [Float], _ space: SpeakerEmbeddingSpace = space) -> SpeakerEnrollment {
            .init(id: UUID(), seriesID: series, participantID: person, meetingID: UUID(), diarizationRevisionID: UUID(),
                  correctionRevisionID: UUID(), speakerID: UUID(), sourceID: UUID(), originalRange: .init(start: 0, end: 3), space: space, vector: vector, createdAt: .now)
        }
        let exact = enrollment(participant, [1,0,0]), different = enrollment(other, [0,1,0])
        let otherSpace = enrollment(other, [1,0,0], .init(modelID: "model", modelVersion: "2", runtimeVersion: "coreml-1", dimension: 3))
        try await store.enroll(exact); try await store.enroll(different); try await store.enroll(otherSpace)
        do { try await store.enroll(enrollment(participant, [Float.nan,0,0])); fatalError("invalid embedding accepted") } catch SpeakerIdentityError.invalidEmbedding {}
        let reopened = LocalSpeakerEnrollmentStore(root: root), saved = try await reopened.enrollments(seriesID: series)
        let candidates = try SpeakerIdentityMatching.suggestions(vector: [1,0,0], space: space, seriesID: series, excludingMeetingID: meeting, enrollments: saved)
        precondition(candidates.count == 2 && candidates[0].participantID == participant && candidates[0].score == 1 && candidates[1].score == 0)
        let excluding = try SpeakerIdentityMatching.suggestions(vector: [1,0,0], space: space, seriesID: series, excludingMeetingID: exact.meetingID, enrollments: saved)
        precondition(excluding.count == 1 && excluding[0].participantID == other)
        let mode = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("speaker-profiles/enrollments.json").path)[.posixPermissions] as! NSNumber
        precondition(mode.intValue & 0o077 == 0)
        try await reopened.removeParticipant(seriesID: series, participantID: participant)
        let remaining = try await reopened.enrollments(seriesID: series); precondition(remaining.count == 2)
        try await reopened.removeSeries(id: series)
        let empty = try await reopened.enrollments(seriesID: series); precondition(empty.isEmpty)
        print("Speaker identity storage and suggestion checks passed")
    }
}
