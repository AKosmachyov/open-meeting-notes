import Foundation

/// A shared startup barrier prevents recovery and capture from overlapping.
/// A cooperative OS file lock excludes other app instances using this store.
@MainActor final class RecordingStartup {
    private let root: URL
    private let repository: LocalMeetingRepository
    private let finishPendingDeletions: @Sendable () async throws -> Void
    private var lease: RecordingOwnershipLease?
    private var task: Task<Void, Error>?
    private var generation = 0

    init(root: URL, repository: LocalMeetingRepository,
         finishPendingDeletions: @escaping @Sendable () async throws -> Void = {}) {
        self.root = root
        self.repository = repository
        self.finishPendingDeletions = finishPendingDeletions
    }

    func prepare() async throws {
        if let task { return try await task.value }
        let lease: RecordingOwnershipLease
        do { lease = try RecordingOwnershipLease(root: root) }
        catch RecordingOwnershipLease.LeaseError.inUse { throw RecordingPreparationError.storageInUse }
        catch { throw RecordingPreparationError.recoveryUnavailable }
        self.lease = lease
        let service = RecordingRecoveryService(repository: repository)
        generation += 1
        let current = generation
        let finishPendingDeletions = self.finishPendingDeletions
        let root = self.root
        let pending = Task {
            do {
                try ImportAudioStaging(root: root).recover()
                try await finishPendingDeletions()
                try await service.recoverInterruptedSessions()
                try await repository.recoverInterruptedProcessing()
            }
            catch { throw RecordingPreparationError.recoveryUnavailable }
        }
        task = pending
        do { try await pending.value }
        catch {
            // A retry must be able to reacquire the lease and resume already
            // committed, idempotent recovery without clearing a newer attempt.
            if generation == current { task = nil; self.lease = nil }
            throw error
        }
    }
}
