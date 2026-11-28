import Foundation

actor StartDiagnostics: ProcessingDiagnostics { func record(_ event: ProcessingDiagnosticEvent) {} }
@MainActor struct StartLanguages: LanguagePreferencesStore {
    func load() throws -> LanguagePreferences { try LanguagePreferences(["en-US"]) }
    func save(_ preferences: LanguagePreferences) throws {}
}
actor StartEngine: FileTranscribing {
    enum Behavior { case succeed, fail, wait }
    let behavior: Behavior
    init(_ behavior: Behavior) { self.behavior = behavior }
    func capabilities() -> TranscriptionCapabilities {
        TranscriptionCapabilities(modes: [.file], supportsDiarization: false, languages: .any, languageRestriction: .hintOnly, worksOffline: true, checkpoint: .none, availability: .available)
    }
    func transcribe(_ request: FileTranscriptionRequest, progress: @escaping @Sendable (TranscriptionProgress) async -> Void) async throws -> TranscriptionOutput {
        if behavior == .fail { throw TranscriptionError.failed }
        if behavior == .wait { try await Task.sleep(for: .seconds(10)) }
        return TranscriptionOutput(inputRevisionID: request.inputRevisionID, segments: [TimedTranscriptSegment(id: UUID(), text: "new", originalRange: AudioRange(start: 2, end: 3), language: "en", sourceID: request.chunks[0].sourceID)])
    }
}
@main struct StartStoredTranscriptionCheck {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-start-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalMeetingRepository(root: root), diagnostics = StartDiagnostics()
        let runner = TranscriptJobRunner(store: store, diagnostics: diagnostics)
        let id = UUID(), revision = UUID(), source = UUID()
        let range = AudioRange(start: 1, end: 4)
        let old = TranscriptRevision(id: UUID(), sourceAudioRevisionID: revision, originalRange: range, text: "old")
        let chunk = AudioChunk(id: UUID(), relativePath: "fixture.caf", originalRange: AudioRange(start: 0, end: 5))
        let note = GeneratedNotes(id: UUID(), transcriptRevisionID: old.id, text: "keep")
        try await store.save(Meeting(id: id, title: "fixture", createdAt: .now, audio: [AudioSource(id: source, kind: "microphone", chunks: [chunk])], audioRevisionID: revision, activeRange: range, transcriptRevisions: [old], notes: [note]))
        func use(_ behavior: StartEngine.Behavior) -> StartStoredTranscription {
            StartStoredTranscription(repository: store, store: store, runner: runner, transcriber: StartEngine(behavior), languageDefaults: StartLanguages(), prepareEngine: { _ in })
        }
        let failed = try await use(.fail)(meetingID: id)
        let failedStopped = await runner.waitUntilStopped([failed], timeout: .seconds(2)); precondition(failedStopped)
        var meeting = try await store.list()[0]
        precondition(meeting.jobs.last?.state == .failed && meeting.transcriptRevisions == [old] && meeting.notes[0].isStale == nil)
        let cancelled = try await use(.wait)(meetingID: id)
        try await runner.cancel(meetingID: id, jobID: cancelled)
        let cancelledStopped = await runner.waitUntilStopped([cancelled], timeout: .seconds(2)); precondition(cancelledStopped)
        meeting = try await store.list()[0]
        precondition(meeting.jobs.last?.state == .cancelled && meeting.transcriptRevisions == [old])
        let success = try await use(.succeed)(meetingID: id)
        let successStopped = await runner.waitUntilStopped([success], timeout: .seconds(2)); precondition(successStopped)
        meeting = try await LocalMeetingRepository(root: root).list()[0]
        precondition(meeting.jobs.last?.state == .completed && meeting.transcriptRevisions.count == 2)
        precondition(meeting.transcriptRevisions.last?.originalRange == range && meeting.transcriptRevisions.last?.segments?.first?.originalRange == AudioRange(start: 2, end: 3))
        precondition(meeting.notes[0].text == "keep" && meeting.notes[0].isStale == true)
        let stale = try await use(.wait)(meetingID: id)
        let newRevision = UUID()
        try await store.replaceAudio(meetingID: id, expectedRevisionID: revision, newRevisionID: newRevision, sources: meeting.audio, activeRange: range)
        let staleResult = TranscriptRevision(id: UUID(), sourceAudioRevisionID: revision, originalRange: range, text: "stale")
        do { try await store.completeTranscript(meetingID: id, jobID: stale, revision: staleResult); fatalError("stale revision published") } catch ProcessingError.staleInput {}
        try await runner.cancel(meetingID: id, jobID: stale)
        let staleStopped = await runner.waitUntilStopped([stale], timeout: .seconds(2)); precondition(staleStopped)
        meeting = try await store.list()[0]
        precondition(meeting.transcriptRevisions.count == 2 && meeting.transcriptRevisions.last?.text == "new")
        let missing = RecoveryUnavailableChunk(sourceID: source, chunkID: UUID(), range: .init(start: 4, end: 5), reason: .missing)
        let recovered = Meeting(id: UUID(), title: "recovered", createdAt: .now,
            audio: [AudioSource(id: source, kind: "microphone", chunks: [chunk])], audioRevisionID: UUID(),
            recordingRecovery: .init(readableChunkIDs: [chunk.id], unavailable: [missing], durableEnd: 4))
        try await store.save(recovered)
        do { _ = try await use(.succeed)(meetingID: recovered.id); fatalError("incomplete recovered audio accepted") }
        catch TranscriptionError.invalidInput {}
        let rejected = try await store.list().first(where: { $0.id == recovered.id })!
        precondition(rejected.jobs.isEmpty && rejected.transcriptRevisions.isEmpty)
        let trimmed = Meeting(id: UUID(), title: "trimmed recovered", createdAt: .now,
            audio: recovered.audio, audioRevisionID: UUID(), recordingRecovery: recovered.recordingRecovery,
            activeRange: .init(start: 0, end: 4))
        try await store.save(trimmed)
        let trimmedJob = try await use(.succeed)(meetingID: trimmed.id)
        let trimmedStopped = await runner.waitUntilStopped([trimmedJob], timeout: .seconds(2))
        precondition(trimmedStopped)
        let trimmedResult = try await store.list().first(where: { $0.id == trimmed.id })!
        precondition(trimmedResult.jobs.last?.state == .completed)
        print("Stored transcription start checks passed")
    }
}
