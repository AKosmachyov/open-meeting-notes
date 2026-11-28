import Foundation

/// Deletion is durable in stages. A failed cleanup leaves a hidden marker and
/// can safely be resumed on startup; only an owned-file remover is injected.
actor DeleteMeeting {
    enum DeletionError: Error { case processingStillStopping, missingMarker, busy }
    let store: any MeetingDeletionStore
    let cancelAndWait: @Sendable ([UUID]) async throws -> Void
    let removeOwnedAudio: @Sendable (UUID, [String]) async throws -> Void
    private var active: Set<UUID> = []

    init(store: any MeetingDeletionStore, cancelAndWait: @escaping @Sendable ([UUID]) async throws -> Void,
         removeOwnedAudio: @escaping @Sendable (UUID, [String]) async throws -> Void) {
        self.store = store
        self.cancelAndWait = cancelAndWait
        self.removeOwnedAudio = removeOwnedAudio
    }

    func callAsFunction(meetingID: UUID) async throws {
        guard active.insert(meetingID).inserted else { throw DeletionError.busy }
        defer { active.remove(meetingID) }
        let jobs = try await store.beginDeletion(meetingID: meetingID)
        try await cancelAndWait(jobs)
        guard let meeting = try await store.pendingDeletions().first(where: { $0.id == meetingID }) else {
            throw DeletionError.missingMarker
        }
        try await finish(meeting)
    }

    func finishPending() async throws {
        for meeting in try await store.pendingDeletions() {
            guard active.insert(meeting.id).inserted else { throw DeletionError.busy }
            defer { active.remove(meeting.id) }
            let cancelledJobs = meeting.jobs.filter { $0.state == .cancelled }.map(\.id) +
                (meeting.diarizationJobs ?? []).filter { $0.state == .cancelled }.map(\.id) +
                (meeting.noteGenerationJobs ?? []).filter { $0.state == .cancelled }.map(\.id)
            try await cancelAndWait(cancelledJobs)
            try await finish(meeting)
        }
    }

    private func finish(_ meeting: Meeting) async throws {
        let paths = meeting.audio.flatMap { $0.chunks.map(\.relativePath) } +
            (meeting.pendingRecordingChunks ?? []).map { $0.chunk.relativePath }
        try await removeOwnedAudio(meeting.id, Array(Set(paths)).sorted())
        try await store.completeDeletion(meetingID: meeting.id)
    }
}
