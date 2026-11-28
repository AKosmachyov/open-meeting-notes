import Foundation

/// Series metadata and its cleanup intent commit together. Profile removal is
/// idempotent and retried independently of recording startup after interruption.
@MainActor struct SeriesProfileCoordinator {
    enum Error: Swift.Error { case busy, cleanupPending }
    let series: any SpeakerProfileCleanupStore
    let profiles: any SpeakerEnrollmentStore
    let registry: SpeakerIdentityWorkRegistry

    func save(_ value: MeetingSeries) async throws {
        guard await registry.closeSeriesAndWait(id: value.id) else { throw Error.busy }
        do {
            try await cleanLocked(seriesID: value.id)
            try await series.saveSeries(value)
            do { try await cleanLocked(seriesID: value.id) } catch { throw Error.cleanupPending }
            await registry.reopenSeries(id: value.id)
        } catch { await registry.reopenSeries(id: value.id); throw error }
    }

    func delete(_ id: UUID) async throws {
        guard await registry.closeSeriesAndWait(id: id) else { throw Error.busy }
        do {
            try await cleanLocked(seriesID: id)
            try await series.deleteSeries(id: id)
            do { try await cleanLocked(seriesID: id) } catch { throw Error.cleanupPending }
            await registry.reopenSeries(id: id)
        } catch { await registry.reopenSeries(id: id); throw error }
    }

    func recover() async throws {
        let ids = Set(try await series.pendingSpeakerProfileCleanups().map(\.seriesID))
        var deferred = false
        for id in ids {
            // Another operation may own the fence, or active work may not
            // have drained yet. Leave the durable intent for a later retry.
            guard await registry.closeSeriesAndWait(id: id) else { deferred = true; continue }
            do { try await cleanLocked(seriesID: id); await registry.reopenSeries(id: id) }
            catch { await registry.reopenSeries(id: id); throw error }
        }
        if deferred { throw Error.busy }
    }

    private func cleanLocked(seriesID: UUID) async throws {
        for item in try await series.pendingSpeakerProfileCleanups() where item.seriesID == seriesID {
            if let participantID = item.participantID { try await profiles.removeParticipant(seriesID: seriesID, participantID: participantID) }
            else { try await profiles.removeSeries(id: seriesID) }
            try await series.completeSpeakerProfileCleanup(id: item.id)
        }
    }
}
