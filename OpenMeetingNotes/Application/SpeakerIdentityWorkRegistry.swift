import Foundation

/// Keeps audio available while a bounded embedding read is in progress. Once
/// deletion starts, new readers are fenced and cleanup waits for existing ones.
actor SpeakerIdentityWorkRegistry {
    private var closing: Set<UUID> = []
    private var active: [UUID: Set<UUID>] = [:]
    private var closedSeries: Set<UUID> = []
    private var seriesTokens: [UUID: Set<UUID>] = [:]
    func begin(meetingID: UUID) throws -> UUID {
        guard !closing.contains(meetingID) else { throw SpeakerIdentityError.staleInput }
        let token = UUID(); active[meetingID, default: []].insert(token); return token
    }
    func end(meetingID: UUID, token: UUID) {
        active[meetingID]?.remove(token)
        if active[meetingID]?.isEmpty == true { active.removeValue(forKey: meetingID) }
        for id in Array(seriesTokens.keys) {
            seriesTokens[id]?.remove(token)
            if seriesTokens[id]?.isEmpty == true { seriesTokens.removeValue(forKey: id) }
        }
    }
    func attach(seriesID: UUID, token: UUID) throws {
        guard !closedSeries.contains(seriesID) else { throw SpeakerIdentityError.staleInput }
        seriesTokens[seriesID, default: []].insert(token)
    }
    func closeSeriesAndWait(id: UUID, timeout: Duration = .seconds(5)) async -> Bool {
        guard closedSeries.insert(id).inserted else { return false }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while seriesTokens[id]?.isEmpty == false {
            guard ContinuousClock.now < deadline else { closedSeries.remove(id); return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }
    func reopenSeries(id: UUID) { closedSeries.remove(id) }
    func closeAndWait(meetingID: UUID, timeout: Duration = .seconds(5)) async -> Bool {
        closing.insert(meetingID)
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while active[meetingID]?.isEmpty == false {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }
}
