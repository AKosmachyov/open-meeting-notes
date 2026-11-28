import Foundation

final class SeriesWriteFault: @unchecked Sendable {
    private let lock = NSLock()
    private var fail = false
    func failNext() { lock.lock(); defer { lock.unlock() }; fail = true }
    func write(_ data: Data, _ url: URL) throws {
        lock.lock(); let shouldFail = fail; fail = false; lock.unlock()
        if shouldFail { throw CocoaError(.fileWriteUnknown) }
        try data.write(to: url, options: .atomic)
    }
}
actor CleanupFixtureProfiles: SpeakerEnrollmentStore {
    enum Failure: Error { case injected }
    private var fail = false
    private var afterParticipantRemoval: (@Sendable () -> Void)?
    private(set) var removedParticipants: [UUID] = []
    private(set) var removedSeries: [UUID] = []
    func failNext() { fail = true }
    func afterNextParticipantRemoval(_ action: @escaping @Sendable () -> Void) { afterParticipantRemoval = action }
    func enroll(_ item: SpeakerEnrollment) {}
    func enrollments(seriesID: UUID) -> [SpeakerEnrollment] { [] }
    func removeEnrollment(id: UUID) {}
    func removeMeeting(id: UUID) {}
    func removeParticipant(seriesID: UUID, participantID: UUID) throws {
        if fail { fail = false; throw Failure.injected }
        removedParticipants.append(participantID)
        let action = afterParticipantRemoval; afterParticipantRemoval = nil; action?()
    }
    func removeSeries(id: UUID) throws {
        if fail { fail = false; throw Failure.injected }
        removedSeries.append(id)
    }
    func snapshot() -> ([UUID], [UUID]) { (removedParticipants, removedSeries) }
}
@main struct SeriesProfileCleanupCheck {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-series-cleanup-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let fault = SeriesWriteFault()
        let repository = LocalMeetingRepository(root: root, writeData: { data, url in try fault.write(data, url) })
        let profiles = CleanupFixtureProfiles(), registry = SpeakerIdentityWorkRegistry()
        let service = SeriesProfileCoordinator(series: repository, profiles: profiles, registry: registry)
        let id = UUID(), removed = Participant(id: UUID(), name: "Alex"), retained = Participant(id: UUID(), name: "Sam")
        let original = MeetingSeries(id: id, title: "fixture", participants: [removed, retained])
        try await service.save(original)
        var edited = original; edited.participants = [retained]
        fault.failNext()
        do { try await service.save(edited); fatalError("failed metadata write accepted") } catch is CocoaError {}
        let unchanged = try await repository.listSeries().first!
        let noCleanup = await profiles.snapshot()
        precondition(unchanged == original && noCleanup.0.isEmpty)
        await profiles.failNext()
        do { try await service.save(edited); fatalError("cleanup failure hidden") } catch SeriesProfileCoordinator.Error.cleanupPending {}
        let saved = try await repository.listSeries().first!, pending = try await repository.pendingSpeakerProfileCleanups()
        precondition(saved == edited && pending.count == 1 && pending[0].participantID == removed.id)
        do { try await repository.saveSeries(original); fatalError("pending cleanup bypassed") } catch LocalMeetingRepository.StorageError.profileCleanupPending {}
        let reopened = LocalMeetingRepository(root: root, writeData: { data, url in try fault.write(data, url) })
        let recoveryRegistry = SpeakerIdentityWorkRegistry()
        let recovery = SeriesProfileCoordinator(series: reopened, profiles: profiles, registry: recoveryRegistry)
        let locked = await recoveryRegistry.closeSeriesAndWait(id: id)
        precondition(locked)
        do { try await recovery.recover(); fatalError("busy cleanup reported as finished") } catch SeriesProfileCoordinator.Error.busy {}
        await recoveryRegistry.reopenSeries(id: id)
        await profiles.afterNextParticipantRemoval { fault.failNext() }
        do { try await recovery.recover(); fatalError("failed cleanup journal update accepted") } catch is CocoaError {}
        let stillPending = try await reopened.pendingSpeakerProfileCleanups()
        precondition(stillPending.count == 1, "cleanup intent lost after profile removal")
        try await recovery.recover()
        let after = try await reopened.pendingSpeakerProfileCleanups(), removedAfter = await profiles.snapshot()
        precondition(after.isEmpty && removedAfter.0 == [removed.id, removed.id] && removedAfter.1.isEmpty)
        await profiles.failNext()
        do { try await recovery.delete(id); fatalError("series cleanup failure hidden") } catch SeriesProfileCoordinator.Error.cleanupPending {}
        let deleted = try await reopened.listSeries(), deletePending = try await reopened.pendingSpeakerProfileCleanups()
        precondition(deleted.isEmpty && deletePending.count == 1 && deletePending[0].participantID == nil)
        do { try await reopened.saveSeries(original); fatalError("deleted series resurrected before cleanup") } catch LocalMeetingRepository.StorageError.profileCleanupPending {}
        try await recovery.recover()
        let final = try await reopened.pendingSpeakerProfileCleanups(), finalRemovals = await profiles.snapshot()
        precondition(final.isEmpty && finalRemovals.0 == [removed.id, removed.id] && finalRemovals.1 == [id])
        print("Series profile cleanup recovery checks passed")
    }
}
