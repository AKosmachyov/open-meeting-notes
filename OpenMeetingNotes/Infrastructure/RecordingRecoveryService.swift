import Foundation

/// Run only after acquiring the process-wide recording lease and before
/// permitting any capture in this process.
actor RecordingRecoveryService {
    private let repository: LocalMeetingRepository
    private let validator = MacRecoveryAudioValidator()

    init(repository: LocalMeetingRepository) { self.repository = repository }

    func recoverInterruptedSessions() async throws {
        let meetings = try await repository.list()
        for meeting in meetings {
            guard let session = meeting.recordingSession,
                  meeting.recordingRecovery == nil,
                  session.state == .recording || session.state == .paused ||
                    (session.state == .failed && meeting.pendingRecordingChunks?.isEmpty == false) else { continue }
            var availability: [UUID: RecoveryChunkAvailability] = [:]
            for source in meeting.audio {
                for chunk in source.chunks {
                    let url: URL?
                    do { url = try await repository.audioURL(for: chunk.relativePath) }
                    catch LocalMeetingRepository.StorageError.invalidAudioPath {
                        availability[chunk.id] = .corrupt
                        continue
                    }
                    availability[chunk.id] = validator.validate(url: url, expectedRange: chunk.originalRange)
                }
            }
            for pending in meeting.pendingRecordingChunks ?? [] {
                let url: URL?
                do { url = try await repository.audioURL(for: pending.chunk.relativePath) }
                catch LocalMeetingRepository.StorageError.invalidAudioPath {
                    availability[pending.chunk.id] = .corrupt
                    continue
                }
                availability[pending.chunk.id] = validator.validate(url: url, expectedRange: pending.chunk.originalRange)
            }
            if let plan = try RecordingRecoveryPlan.make(meeting: meeting, availability: availability) {
                try await repository.commitRecovery(plan, expected: meeting)
            }
        }
    }
}
