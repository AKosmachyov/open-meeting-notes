import Foundation

/// A narrow injected facade; the store owns the atomic transition and revision guard.
struct ProcessingCoordinator: Sendable {
    let store: any ProcessingStore
    let diagnostics: any ProcessingDiagnostics

    func cancel(meetingID: UUID, jobID: UUID) async throws {
        try await store.cancel(meetingID: meetingID, jobID: jobID)
        await diagnostics.record(.cancelled)
    }

    func completeTranscript(meetingID: UUID, jobID: UUID, revision: TranscriptRevision) async throws {
        do {
            try await store.completeTranscript(meetingID: meetingID, jobID: jobID, revision: revision)
            await diagnostics.record(.completed)
        } catch {
            await diagnostics.record(.rejected)
            throw error
        }
    }
}

/// A retry is a new durable attempt against the existing audio revision. The
/// caller supplies a configured engine operation before this transaction starts.
struct RetryTranscriptProcessing: Sendable {
    let store: any ProcessingStore
    let runner: TranscriptJobRunner
    let diagnostics: any ProcessingDiagnostics

    func callAsFunction(meetingID: UUID, failedJobID: UUID,
                        operation: @escaping TranscriptJobRunner.Operation) async throws -> UUID {
        let newID = UUID()
        try await store.retry(meetingID: meetingID, jobID: failedJobID, newJobID: newID)
        do {
            try await runner.start(meetingID: meetingID, jobID: newID, operation: operation)
        } catch {
            // Avoid leaving an unstartable attempt permanently queued.
            try? await store.cancel(meetingID: meetingID, jobID: newID)
            throw error
        }
        await diagnostics.record(.retried)
        return newID
    }
}

/// Deliberately accepts only fixed event codes, never arbitrary errors or meeting content.
enum ProcessingDiagnosticEvent: String, Sendable {
    case completed, cancelled, rejected, failed, retried
}
protocol ProcessingDiagnostics: Sendable {
    func record(_ event: ProcessingDiagnosticEvent) async
}

/// Owns in-process work; persistent state remains authoritative across cancellation races.
actor TranscriptJobRunner {
    typealias Operation = @Sendable () async throws -> TranscriptRevision
    private let store: any ProcessingStore
    private let diagnostics: any ProcessingDiagnostics
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var cancelling: Set<UUID> = []
    private var starting: Set<UUID> = []

    init(store: any ProcessingStore, diagnostics: any ProcessingDiagnostics) {
        self.store = store
        self.diagnostics = diagnostics
    }

    func start(meetingID: UUID, jobID: UUID, operation: @escaping Operation) async throws {
        guard tasks[jobID] == nil, !cancelling.contains(jobID), starting.insert(jobID).inserted else { throw ProcessingError.invalidTransition }
        defer { starting.remove(jobID); cancelling.remove(jobID) }
        try await store.start(meetingID: meetingID, jobID: jobID)
        // Cancellation may have entered this actor while the store was starting the job.
        guard !cancelling.contains(jobID) else { return }
        tasks[jobID] = Task {
            do {
                let revision = try await operation()
                try Task.checkCancellation()
                try await store.completeTranscript(meetingID: meetingID, jobID: jobID, revision: revision)
                await diagnostics.record(.completed)
            } catch is CancellationError {
                // cancel() persists the cancellation before signalling this task.
            } catch {
                // Some engines surface their own cancellation error instead of CancellationError.
                if Task.isCancelled { self.finished(jobID); return }
                // A cancellation or newer revision can win before failure is recorded.
                let failure: ProcessingFailure = error is TranscriptOverlapReconciler.ReconciliationError ? .resumeConflict : .unknown
                try? await store.fail(meetingID: meetingID, jobID: jobID, failure: failure)
                await diagnostics.record(.failed)
            }
            self.finished(jobID)
        }
    }

    func cancel(meetingID: UUID, jobID: UUID) async throws {
        guard cancelling.insert(jobID).inserted else { throw ProcessingError.invalidTransition }
        defer { if !starting.contains(jobID) { cancelling.remove(jobID) } }
        try await store.cancel(meetingID: meetingID, jobID: jobID)
        tasks[jobID]?.cancel()
        await diagnostics.record(.cancelled)
    }

    /// Call only after the deletion transaction has durably cancelled jobs.
    /// A start suspended in the store is fenced before it can launch work.
    func cancelAfterDeletion(_ jobIDs: [UUID]) {
        for id in jobIDs {
            if starting.contains(id) { cancelling.insert(id) }
            tasks[id]?.cancel()
        }
    }

    /// Do not delete files while a non-cooperative worker still uses them.
    func waitUntilStopped(_ jobIDs: [UUID], timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while jobIDs.contains(where: { tasks[$0] != nil || starting.contains($0) }) {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    private func finished(_ jobID: UUID) { tasks.removeValue(forKey: jobID) }
}
