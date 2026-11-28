import Foundation

actor RetryTestDiagnostics: ProcessingDiagnostics { func record(_ event: ProcessingDiagnosticEvent) {} }
@MainActor struct RetryTestLanguageDefaults: LanguagePreferencesStore {
    func load() throws -> LanguagePreferences { try LanguagePreferences(["en-US"]) }
    func save(_ preferences: LanguagePreferences) throws {}
}
actor RetryTestTranscriber: FileTranscribing {
    let fail: Bool
    let expectedLanguages: Set<String>
    init(fail: Bool, expectedLanguages: Set<String> = ["en-US"]) { self.fail = fail; self.expectedLanguages = expectedLanguages }
    func capabilities() -> TranscriptionCapabilities {
        TranscriptionCapabilities(modes: [.file], supportsDiarization: false, languages: .any, languageRestriction: .hintOnly, worksOffline: true, checkpoint: .none, availability: .available)
    }
    func transcribe(_ request: FileTranscriptionRequest, progress: @escaping @Sendable (TranscriptionProgress) async -> Void) throws -> TranscriptionOutput {
        precondition(request.options.languageHints == expectedLanguages)
        if fail { throw TranscriptionError.failed }
        return TranscriptionOutput(inputRevisionID: request.inputRevisionID, segments: [TimedTranscriptSegment(id: UUID(), text: "new", originalRange: AudioRange(start: 0, end: 1), language: "en", sourceID: request.chunks[0].sourceID)])
    }
}

@main struct RetryStoredTranscriptionCheck {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-retry-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalMeetingRepository(root: root)
        let id = UUID(), revision = UUID(), source = UUID(), failed = UUID()
        let chunk = AudioChunk(id: UUID(), relativePath: "missing-but-valid.caf", originalRange: AudioRange(start: 0, end: 1))
        let old = TranscriptRevision(id: UUID(), sourceAudioRevisionID: revision, originalRange: nil, text: "previous")
        let meeting = Meeting(id: id, title: "Fixture", createdAt: .now, audio: [AudioSource(id: source, kind: "microphone", chunks: [chunk])], audioRevisionID: revision, transcriptRevisions: [old], jobs: [ProcessingJob(id: failed, state: .failed, inputRevisionID: revision)])
        try await store.save(meeting)
        let diagnostics = RetryTestDiagnostics(), runner = TranscriptJobRunner(store: store, diagnostics: diagnostics)
        let defaults = RetryTestLanguageDefaults()
        let preflightFailure = RetryStoredTranscription(repository: store, store: store, runner: runner, diagnostics: diagnostics, transcriber: RetryTestTranscriber(fail: false), languageDefaults: defaults, prepareEngine: { _ in throw TranscriptionError.assetsMissing })
        do { try await preflightFailure(meetingID: id, jobID: failed); fatalError("missing assets accepted") } catch TranscriptionError.assetsMissing {}
        let before = try await store.list()[0]
        precondition(before.jobs.count == 1 && before.transcriptRevisions == [old])
        let failing = RetryStoredTranscription(repository: store, store: store, runner: runner, diagnostics: diagnostics, transcriber: RetryTestTranscriber(fail: true), languageDefaults: defaults, prepareEngine: { _ in })
        try await failing(meetingID: id, jobID: failed)
        var state = try await store.list()[0]
        let failureID = state.jobs.last!.id
        let failedStopped = await runner.waitUntilStopped([failureID], timeout: .seconds(2))
        precondition(failedStopped)
        state = try await store.list()[0]
        precondition(state.jobs.last?.state == .failed && state.transcriptRevisions == [old] && state.audioRevisionID == revision)
        let success = RetryStoredTranscription(repository: store, store: store, runner: runner, diagnostics: diagnostics, transcriber: RetryTestTranscriber(fail: false), languageDefaults: defaults, prepareEngine: { _ in })
        try await success(meetingID: id, jobID: failureID)
        state = try await store.list()[0]
        let successID = state.jobs.last!.id
        let completed = await runner.waitUntilStopped([successID], timeout: .seconds(2))
        precondition(completed)
        state = try await LocalMeetingRepository(root: root).list()[0]
        precondition(state.jobs.last?.state == .completed && state.audio == meeting.audio && state.transcriptRevisions.first == old)
        precondition(state.transcriptRevisions.last?.segments?.first?.sourceID == source && state.transcriptRevisions.last?.text == "new")
        let otherID = UUID(), otherJob = UUID(), otherRevision = UUID()
        var other = Meeting(id: otherID, title: "Override", createdAt: .now, audio: [AudioSource(id: source, kind: "microphone", chunks: [chunk])], audioRevisionID: otherRevision, jobs: [ProcessingJob(id: otherJob, state: .failed, inputRevisionID: otherRevision)])
        other.preferredLanguages = ["ru-RU"]
        try await store.save(other)
        let overrideRetry = RetryStoredTranscription(repository: store, store: store, runner: runner, diagnostics: diagnostics,
            transcriber: RetryTestTranscriber(fail: false, expectedLanguages: ["ru-RU"]), languageDefaults: defaults, prepareEngine: { preferences in
                precondition(preferences.identifiers == ["ru-RU"])
            })
        try await overrideRetry(meetingID: otherID, jobID: otherJob)
        let overrideJob = try await store.list().first { $0.id == otherID }!.jobs.last!.id
        let overrideStopped = await runner.waitUntilStopped([overrideJob], timeout: .seconds(2))
        precondition(overrideStopped)
        let recoveredID = UUID(), recoveredAudio = UUID(), recoveredJob = UUID()
        let recovered = Meeting(id: recoveredID, title: "Incomplete recovery", createdAt: .now,
            audio: [AudioSource(id: source, kind: "microphone", chunks: [chunk])], audioRevisionID: recoveredAudio,
            recordingRecovery: .init(readableChunkIDs: [], unavailable: [.init(sourceID: source, chunkID: chunk.id, range: chunk.originalRange, reason: .corrupt)], durableEnd: 0),
            jobs: [.init(id: recoveredJob, state: .failed, inputRevisionID: recoveredAudio)])
        try await store.save(recovered)
        do { try await success(meetingID: recoveredID, jobID: recoveredJob); fatalError("incomplete retry accepted") }
        catch TranscriptionError.invalidInput {}
        let rejected = try await store.list().first(where: { $0.id == recoveredID })!
        precondition(rejected.jobs.count == 1 && rejected.transcriptRevisions.isEmpty)
        print("Stored transcription retry checks passed")
    }
}
