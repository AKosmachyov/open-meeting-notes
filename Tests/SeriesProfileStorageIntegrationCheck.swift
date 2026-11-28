import Foundation

@main struct SeriesProfileStorageIntegrationCheck {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-profile-storage-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalMeetingRepository(root: root), profiles = LocalSpeakerEnrollmentStore(root: root)
        let firstSeries = UUID(), secondSeries = UUID(), removed = Participant(id: UUID(), name: "Alex"), retained = Participant(id: UUID(), name: "Sam")
        let original = MeetingSeries(id: firstSeries, title: "first", participants: [removed, retained])
        try await store.saveSeries(original)
        try await store.saveSeries(.init(id: secondSeries, title: "second", participants: [removed]))
        let meetingID = UUID()
        try await store.createOccurrence(seriesID: firstSeries, meetingID: meetingID, audioRevisionID: UUID(), audio: [])
        let space = SpeakerEmbeddingSpace(modelID: "fixture", modelVersion: "1", runtimeVersion: "1", dimension: 2)
        func enrollment(_ series: UUID, _ participant: UUID) -> SpeakerEnrollment {
            .init(id: UUID(), seriesID: series, participantID: participant, meetingID: UUID(), diarizationRevisionID: UUID(), correctionRevisionID: UUID(),
                  speakerID: UUID(), sourceID: UUID(), originalRange: .init(start: 0, end: 3), space: space, vector: [1, 0], createdAt: .now)
        }
        try await profiles.enroll(enrollment(firstSeries, removed.id))
        try await profiles.enroll(enrollment(firstSeries, retained.id))
        try await profiles.enroll(enrollment(secondSeries, removed.id))
        // Commit the edit but simulate process interruption before cleanup.
        var edited = original; edited.participants = [retained]
        try await store.saveSeries(edited)
        let before = try await LocalSpeakerEnrollmentStore(root: root).enrollments(seriesID: firstSeries)
        precondition(before.count == 2)
        let reopened = LocalMeetingRepository(root: root), freshProfiles = LocalSpeakerEnrollmentStore(root: root)
        let recovery = SeriesProfileCoordinator(series: reopened, profiles: freshProfiles, registry: SpeakerIdentityWorkRegistry())
        try await recovery.recover()
        let after = try await freshProfiles.enrollments(seriesID: firstSeries), untouched = try await freshProfiles.enrollments(seriesID: secondSeries)
        let pending = try await reopened.pendingSpeakerProfileCleanups()
        precondition(after.map(\.participantID) == [retained.id] && untouched.map(\.participantID) == [removed.id] && pending.isEmpty)
        // A second interrupted cleanup removes only the deleted series' profile.
        try await reopened.deleteSeries(id: firstSeries)
        let restarted = SeriesProfileCoordinator(series: LocalMeetingRepository(root: root), profiles: LocalSpeakerEnrollmentStore(root: root), registry: SpeakerIdentityWorkRegistry())
        try await restarted.recover(); try await restarted.recover()
        let firstAfterDelete = try await freshProfiles.enrollments(seriesID: firstSeries), secondAfterDelete = try await freshProfiles.enrollments(seriesID: secondSeries)
        let meetings = try await reopened.list(), remainingSeries = try await reopened.listSeries()
        precondition(firstAfterDelete.isEmpty && secondAfterDelete.map(\.participantID) == [removed.id])
        precondition(meetings.first(where: { $0.id == meetingID })?.participants == [removed, retained] && remainingSeries.map(\.id) == [secondSeries])
        print("Series profile storage integration checks passed")
    }
}
