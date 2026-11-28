import Foundation

/// Durable state fences late results. Inference is allowed to finish after a
/// cancellation, but it cannot publish or permit file deletion until stopped.
actor DiarizationJobRunner {
    typealias Operation = @Sendable () async throws -> DiarizationRevision
    private let store: any DiarizationStore
    private let diagnostics: any ProcessingDiagnostics
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var starting: Set<UUID> = []
    private var cancelling: Set<UUID> = []

    init(store: any DiarizationStore, diagnostics: any ProcessingDiagnostics) {
        self.store = store; self.diagnostics = diagnostics
    }
    func start(meetingID: UUID, jobID: UUID, operation: @escaping Operation) async throws {
        guard tasks[jobID] == nil, !cancelling.contains(jobID), starting.insert(jobID).inserted else { throw ProcessingError.invalidTransition }
        defer { starting.remove(jobID); cancelling.remove(jobID) }
        try await store.startDiarization(meetingID: meetingID, jobID: jobID)
        guard !cancelling.contains(jobID) else { return }
        tasks[jobID] = Task {
            do {
                let result = try await operation()
                try Task.checkCancellation()
                try await store.completeDiarization(meetingID: meetingID, jobID: jobID, revision: result)
                await diagnostics.record(.completed)
            } catch {
                if !Task.isCancelled {
                    try? await store.failDiarization(meetingID: meetingID, jobID: jobID, failure: .unknown)
                    await diagnostics.record(.failed)
                }
            }
            self.finished(jobID)
        }
    }
    func cancel(meetingID: UUID, jobID: UUID) async throws {
        guard cancelling.insert(jobID).inserted else { throw ProcessingError.invalidTransition }
        defer { if !starting.contains(jobID) { cancelling.remove(jobID) } }
        try await store.cancelDiarization(meetingID: meetingID, jobID: jobID)
        tasks[jobID]?.cancel()
        await diagnostics.record(.cancelled)
    }
    func cancelAfterDeletion(_ ids: [UUID]) {
        for id in ids {
            if starting.contains(id) { cancelling.insert(id) }
            tasks[id]?.cancel()
        }
    }
    func waitUntilStopped(_ ids: [UUID], timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ids.contains(where: { tasks[$0] != nil || starting.contains($0) }) {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }
    private func finished(_ id: UUID) { tasks.removeValue(forKey: id) }
}

@MainActor struct StartStoredDiarization {
    let repository: any MeetingRepository
    let store: any DiarizationStore
    let runner: DiarizationJobRunner
    let engine: any FileDiarizing
    let provenance: DiarizationProvenance

    func callAsFunction(meetingID: UUID) async throws -> UUID {
        guard let meeting = try await repository.list().first(where: { $0.id == meetingID }),
              let input = meeting.audioRevisionID else { throw ProcessingError.meetingNotFound }
        guard meeting.recordingSession?.state != .recording, meeting.recordingSession?.state != .paused,
              meeting.pendingRecordingChunks?.isEmpty != false else { throw ProcessingError.invalidTransition }
        guard ProcessingAudioAvailability.isComplete(meeting) else { throw DiarizationError.invalidInput }
        let chunks = meeting.audio.flatMap { source in
            source.chunks.map { DiarizationAudioChunk(sourceID: source.id, relativePath: $0.relativePath, originalRange: $0.originalRange) }
        }
        guard !chunks.isEmpty else { throw DiarizationError.invalidInput }
        switch await engine.capabilities().availability {
        case .available: break
        case .assetsMissing: throw DiarizationError.assetsMissing
        default: throw DiarizationError.unavailable
        }
        let request = DiarizationRequest(inputRevisionID: input, activeRange: meeting.activeRange, chunks: chunks)
        let jobID = UUID()
        try await store.enqueueDiarization(meetingID: meetingID, job: .init(id: jobID, inputRevisionID: input,
            originalRange: meeting.activeRange, provenance: provenance, state: .queued, selectionRevisionID: meeting.audioSelection?.id))
        do { try await runner.start(meetingID: meetingID, jobID: jobID) { try await engine.diarize(request) } }
        catch { try? await store.cancelDiarization(meetingID: meetingID, jobID: jobID); throw error }
        return jobID
    }
}
