import Foundation

/// Adds downstream consumers to a recording segment without awaiting model
/// loading, inference, persistence, or finalization in the recording stop path.
struct LiveRecordingSessionSegment: RecordingSessionSegment {
    let recording: any RecordingSessionSegment
    let consumers: [UUID: LiveTranscriptionCoordinator]

    func begin() async throws -> [UUID: RecordingTrackOutcome] {
        for consumer in consumers.values { await consumer.start() }
        return try await recording.begin()
    }
    func finish() async throws -> [UUID: RecordingTrackStatus] {
        let result = try await recording.finish()
        for (sourceID, status) in result {
            guard let end = status.end, let consumer = consumers[sourceID] else { continue }
            // The source and writer are already stopped. Never make recording
            // cleanup wait for a slow transcription engine or its storage.
            Task { await consumer.end(at: end) }
        }
        return result
    }
    func currentActiveTime() async -> Double? { await recording.currentActiveTime() }
    func currentStatus() async -> [UUID: RecordingTrackStatus] { await recording.currentStatus() }
}
