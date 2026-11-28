import Foundation

/// A plan covers committed chunks; uncommitted staging files have no reliable timeline.
nonisolated struct RecordingRecoveryPlan: Equatable, Sendable {
    let meetingID: UUID
    let revisionID: UUID
    let durableEnd: Double
    let readableChunkIDs: [UUID]
    let unavailable: [RecoveryUnavailableChunk]

    enum PlanError: Error, Equatable { case missingRevision, incompleteValidation, unexpectedValidation }

    /// Build a deterministic report without mutating source metadata or audio.
    /// Validation must cover every referenced chunk exactly, including missing
    /// files; guessing availability would make a partial recovery misleading.
    static func make(meeting: Meeting, availability: [UUID: RecoveryChunkAvailability]) throws -> Self? {
        guard let session = meeting.recordingSession, meeting.recordingRecovery == nil,
              session.state == .recording || session.state == .paused ||
                (session.state == .failed && meeting.pendingRecordingChunks?.isEmpty == false) else { return nil }
        guard let revision = meeting.audioRevisionID else { throw PlanError.missingRevision }
        let committed = meeting.audio.flatMap { source in source.chunks.map { (source.id, $0) } }
        let pending = (meeting.pendingRecordingChunks ?? []).map { ($0.sourceID, $0.chunk) }
        let chunks = committed + pending
        let ids = Set(chunks.map { $0.1.id })
        guard ids.count == chunks.count, ids.isSubset(of: Set(availability.keys)) else { throw PlanError.incompleteValidation }
        guard Set(availability.keys).isSubset(of: ids) else { throw PlanError.unexpectedValidation }
        var readable: [UUID] = []
        var unavailable: [RecoveryUnavailableChunk] = []
        var durableEnd = 0.0
        for (sourceID, chunk) in chunks {
            guard let result = availability[chunk.id] else { throw PlanError.incompleteValidation }
            if result == .readable {
                readable.append(chunk.id)
                durableEnd = max(durableEnd, chunk.originalRange.end)
            } else {
                unavailable.append(RecoveryUnavailableChunk(sourceID: sourceID, chunkID: chunk.id,
                                                             range: chunk.originalRange, reason: result))
            }
        }
        return Self(meetingID: meeting.id, revisionID: revision, durableEnd: durableEnd,
                    readableChunkIDs: readable, unavailable: unavailable)
    }
}
