import Foundation

/// A capture segment owns switchboards, but never waits for their engines when
/// finishing the audio writers.
struct SwitchableLiveRecordingSessionSegment: RecordingSessionSegment {
    let recording: any RecordingSessionSegment
    let boards: [UUID: LiveSourceSwitchboard]
    let initial: any LiveTranscribing
    func begin() async throws -> [UUID: RecordingTrackOutcome] {
        for board in boards.values { await board.start(initial) }
        return try await recording.begin()
    }
    func finish() async throws -> [UUID: RecordingTrackStatus] {
        let result = try await recording.finish()
        for (source, status) in result {
            guard let end = status.end, let board = boards[source] else { continue }
            Task { await board.end(at: end) }
        }
        return result
    }
    func currentActiveTime() async -> Double? { await recording.currentActiveTime() }
    func currentStatus() async -> [UUID: RecordingTrackStatus] { await recording.currentStatus() }
}
