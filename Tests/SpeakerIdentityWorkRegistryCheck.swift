import Foundation
@main struct SpeakerIdentityWorkRegistryCheck {
    static func main() async throws {
        let registry = SpeakerIdentityWorkRegistry(), meeting = UUID(), series = UUID()
        let token = try await registry.begin(meetingID: meeting); try await registry.attach(seriesID: series, token: token)
        let stillActive = await registry.closeAndWait(meetingID: meeting, timeout: .milliseconds(1))
        precondition(!stillActive)
        do { _ = try await registry.begin(meetingID: meeting); fatalError("new reader bypassed deletion") } catch SpeakerIdentityError.staleInput {}
        let busySeries = await registry.closeSeriesAndWait(id: series, timeout: .milliseconds(1)); precondition(!busySeries)
        await registry.end(meetingID: meeting, token: token)
        let stopped = await registry.closeAndWait(meetingID: meeting); precondition(stopped)
        let seriesStopped = await registry.closeSeriesAndWait(id: series); precondition(seriesStopped)
        let another = try await registry.begin(meetingID: UUID())
        do { try await registry.attach(seriesID: series, token: another); fatalError("new profile operation bypassed deletion") } catch SpeakerIdentityError.staleInput {}
        await registry.reopenSeries(id: series)
        try await registry.attach(seriesID: series, token: another)
        print("Speaker identity deletion fencing checks passed")
    }
}
