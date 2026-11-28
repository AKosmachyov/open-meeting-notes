import Foundation

nonisolated enum ProcessingDiagnosticEvent: String, Sendable { case completed, cancelled, rejected, failed, retried }
protocol ProcessingDiagnostics: Sendable { func record(_ event: ProcessingDiagnosticEvent) async }
struct DiarizationAvailabilityDiagnostics: ProcessingDiagnostics { func record(_ event: ProcessingDiagnosticEvent) async {} }
actor AvailabilityDiarizer: FileDiarizing {
    let provenance: DiarizationProvenance
    private(set) var requests = 0
    init(provenance: DiarizationProvenance) { self.provenance = provenance }
    func capabilities() -> DiarizationCapabilities { .init(supportsOverlap: true, availability: .available) }
    func diarize(_ request: DiarizationRequest) -> DiarizationRevision {
        requests += 1
        return .init(id: UUID(), sourceAudioRevisionID: request.inputRevisionID, originalRange: request.activeRange, provenance: provenance, turns: [])
    }
    func count() -> Int { requests }
}
@main struct DiarizationAvailabilityCheck {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-diarization-availability-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalMeetingRepository(root: root), source = UUID(), chunk = AudioChunk(id: UUID(), relativePath: "fixture.caf", originalRange: .init(start: 0, end: 4))
        let missing = RecoveryUnavailableChunk(sourceID: source, chunkID: UUID(), range: .init(start: 4, end: 5), reason: .missing)
        let provenance = DiarizationProvenance(modelID: "fixture", modelVersion: "1", runtimeVersion: "1")
        let engine = AvailabilityDiarizer(provenance: provenance), runner = DiarizationJobRunner(store: store, diagnostics: DiarizationAvailabilityDiagnostics())
        let start = StartStoredDiarization(repository: store, store: store, runner: runner, engine: engine, provenance: provenance)
        let recovered = Meeting(id: UUID(), title: "incomplete", createdAt: .now, audio: [.init(id: source, kind: "microphone", chunks: [chunk])],
            audioRevisionID: UUID(), recordingRecovery: .init(readableChunkIDs: [chunk.id], unavailable: [missing], durableEnd: 4))
        try await store.save(recovered)
        do { _ = try await start(meetingID: recovered.id); fatalError("incomplete audio accepted") } catch DiarizationError.invalidInput {}
        let untouched = try await store.list().first(where: { $0.id == recovered.id })!
        let count = await engine.count()
        precondition((untouched.diarizationJobs ?? []).isEmpty && count == 0)
        let trimmed = Meeting(id: UUID(), title: "intact selection", createdAt: .now, audio: recovered.audio,
            audioRevisionID: UUID(), recordingRecovery: recovered.recordingRecovery, activeRange: .init(start: 0, end: 4))
        try await store.save(trimmed)
        let job = try await start(meetingID: trimmed.id)
        let stopped = await runner.waitUntilStopped([job], timeout: .seconds(2))
        let result = try await store.list().first(where: { $0.id == trimmed.id })!
        precondition(stopped && result.diarizationJobs?.last?.state == .completed)
        print("Diarization audio availability checks passed")
    }
}
