import Foundation
actor ResumeDiagnostics: ProcessingDiagnostics { func record(_ event: ProcessingDiagnosticEvent) {} }
@MainActor struct ResumeLanguages: LanguagePreferencesStore {
    func load() throws -> LanguagePreferences { try LanguagePreferences(["en-US"]) }
    func save(_ preferences: LanguagePreferences) throws {}
}
actor ResumeEngine: CheckpointingFileTranscribing {
    nonisolated let checkpointEngineID = "test-engine"
    nonisolated let checkpointEngineVersion: String
    let pause: Bool
    let divergent: Bool
    let blockingSource: UUID?
    init(pause: Bool, version: String = "1", divergent: Bool = false, blockingSource: UUID? = nil) {
        self.pause = pause; self.checkpointEngineVersion = version; self.divergent = divergent; self.blockingSource = blockingSource
    }
    func capabilities() -> TranscriptionCapabilities {
        .init(modes: [.file], supportsDiarization: false, languages: .any, languageRestriction: .hintOnly, worksOffline: true, checkpoint: .restartWithOverlap, availability: .available)
    }
    func transcribe(_ request: FileTranscriptionRequest, progress: @escaping @Sendable (TranscriptionProgress) async -> Void) async throws -> TranscriptionOutput {
        try await transcribe(request, progress: progress, finalized: { _ in })
    }
    func transcribe(_ request: FileTranscriptionRequest, progress: @escaping @Sendable (TranscriptionProgress) async -> Void, finalized: @escaping @Sendable (TimedTranscriptSegment) async -> Void) async throws -> TranscriptionOutput {
        let source = request.chunks[0].sourceID
        if source == blockingSource { try await Task.sleep(for: .seconds(10)) }
        func segment(_ text: String, _ start: Double, _ end: Double) -> TimedTranscriptSegment {
            .init(id: UUID(), text: text, originalRange: .init(start: start, end: end), language: "en-US", sourceID: source)
        }
        let all = [segment("First sentence.", 1, 2), segment("Repeat.", 4, 5), segment("Repeat.", 7, 8), segment("Final sentence.", 9, 10)]
        let items = (divergent ? [segment("Different words.", 7, 8), segment("Final sentence.", 9, 10)] : all).filter { $0.originalRange!.start >= (request.activeRange?.start ?? 0) }
        if pause {
            for item in items.prefix(3) { await finalized(item) }
            try await Task.sleep(for: .seconds(10))
        }
        return .init(inputRevisionID: request.inputRevisionID, segments: items)
    }
}
@main struct ResumeStoredTranscriptionCheck {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-resume-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalMeetingRepository(root: root), revision = UUID(), id = UUID(), source = UUID()
        let audioRange = AudioRange(start: 0, end: 12)
        let chunk = AudioChunk(id: UUID(), relativePath: "fixture.caf", originalRange: audioRange)
        let old = TranscriptRevision(id: UUID(), sourceAudioRevisionID: revision, originalRange: audioRange, text: "previous")
        try await store.save(Meeting(id: id, title: "fixture", createdAt: .now, audio: [.init(id: source, kind: "microphone", chunks: [chunk])], audioRevisionID: revision, activeRange: audioRange, transcriptRevisions: [old], preferredLanguages: ["ru-RU", "en-US"]))
        let runner = TranscriptJobRunner(store: store, diagnostics: ResumeDiagnostics())
        let start = StartStoredTranscription(repository: store, store: store, runner: runner, transcriber: ResumeEngine(pause: true), languageDefaults: ResumeLanguages(), prepareEngine: { _ in })
        let interrupted = try await start(meetingID: id)
        var checkpoint: StoredTranscriptionCheckpoint?
        for _ in 0..<100 {
            checkpoint = try await store.list()[0].jobs.last?.resumeCheckpoint
            if checkpoint?.finalizedSegments.count == 3 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(checkpoint?.finalizedSegments.count == 3 && checkpoint?.languageIdentifiers == ["ru-RU", "en-US"])
        try await runner.cancel(meetingID: id, jobID: interrupted)
        let stopped = await runner.waitUntilStopped([interrupted], timeout: .seconds(2)); precondition(stopped)
        let reopened = LocalMeetingRepository(root: root)
        let before = try await reopened.list()[0]
        precondition(before.jobs.last?.resumeCheckpoint == checkpoint && before.transcriptRevisions == [old])
        let resume = ResumeStoredTranscription(repository: reopened, store: reopened, processingStore: reopened, runner: runner, transcriber: ResumeEngine(pause: false), languageDefaults: ResumeLanguages(), prepareEngine: { _ in })
        try await reopened.setMeetingLanguages(id: id, override: ["ru-RU"])
        do { _ = try await resume(meetingID: id, jobID: interrupted); fatalError("changed language accepted") }
        catch TranscriptionResumeError.checkpointIncompatible {}
        try await reopened.setMeetingLanguages(id: id, override: ["en-US", "ru-RU"])
        do { _ = try await resume(meetingID: id, jobID: interrupted); fatalError("changed primary language accepted") }
        catch TranscriptionResumeError.checkpointIncompatible {}
        try await reopened.setMeetingLanguages(id: id, override: ["ru-RU", "en-US"])
        let changedEngine = ResumeStoredTranscription(repository: reopened, store: reopened, processingStore: reopened, runner: runner, transcriber: ResumeEngine(pause: false, version: "2"), languageDefaults: ResumeLanguages(), prepareEngine: { _ in })
        do { _ = try await changedEngine(meetingID: id, jobID: interrupted); fatalError("changed engine accepted") }
        catch TranscriptionResumeError.checkpointIncompatible {}
        let divergent = ResumeStoredTranscription(repository: reopened, store: reopened, processingStore: reopened, runner: runner, transcriber: ResumeEngine(pause: false, divergent: true), languageDefaults: ResumeLanguages(), prepareEngine: { _ in })
        let conflict = try await divergent(meetingID: id, jobID: interrupted)
        let conflictStopped = await runner.waitUntilStopped([conflict], timeout: .seconds(2)); precondition(conflictStopped)
        let failed = try await reopened.list()[0]
        precondition(failed.jobs.last?.failure == .resumeConflict && failed.transcriptRevisions == [old] && failed.jobs.last?.resumeCheckpoint == checkpoint)
        let job = try await resume(meetingID: id, jobID: conflict)
        let completed = await runner.waitUntilStopped([job], timeout: .seconds(2)); precondition(completed)
        let after = try await reopened.list()[0]
        precondition(after.jobs.last?.state == .completed && after.transcriptRevisions.first == old)
        precondition(after.transcriptRevisions.last?.segments?.map(\.text) == ["First sentence.", "Repeat.", "Repeat.", "Final sentence."])
        precondition(after.transcriptRevisions.last?.originalRange == audioRange)
        precondition(after.jobs.last?.resumeCheckpoint?.finalizedSegments.count == 4 && after.jobs.last?.resumeCheckpoint?.positions.first?.originalTime == 10)
        do { _ = try await resume(meetingID: id, jobID: conflict); fatalError("changed transcript accepted") }
        catch TranscriptionResumeError.checkpointIncompatible {}
        try await reopened.replaceAudio(meetingID: id, expectedRevisionID: revision, newRevisionID: UUID(), sources: after.audio, activeRange: audioRange)
        do { _ = try await resume(meetingID: id, jobID: conflict); fatalError("changed audio accepted") }
        catch TranscriptionResumeError.checkpointIncompatible {}
        let final = try await reopened.list()[0]
        precondition(final.transcriptRevisions.last?.text == after.transcriptRevisions.last?.text)
        // A second interruption after source one must keep its advanced prefix
        // while source two remains untouched, then complete both independently.
        let first = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let second = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let multiID = UUID(), multiRevision = UUID(), oldJob = UUID()
        let firstChunk = AudioChunk(id: UUID(), relativePath: "one.caf", originalRange: audioRange)
        let secondChunk = AudioChunk(id: UUID(), relativePath: "two.caf", originalRange: audioRange)
        try await reopened.save(Meeting(id: multiID, title: "two sources", createdAt: .now,
            audio: [.init(id: first, kind: "microphone", chunks: [firstChunk]), .init(id: second, kind: "application", chunks: [secondChunk])],
            audioRevisionID: multiRevision, activeRange: audioRange))
        try await reopened.enqueue(meetingID: multiID, job: .init(id: oldJob, state: .queued, inputRevisionID: multiRevision))
        try await reopened.start(meetingID: multiID, jobID: oldJob)
        let firstSegments = [("First sentence.", 1.0, 2.0), ("Repeat.", 4.0, 5.0), ("Repeat.", 7.0, 8.0)].map {
            TimedTranscriptSegment(id: UUID(), text: $0.0, originalRange: .init(start: $0.1, end: $0.2), language: "en-US", sourceID: first)
        }
        let cp = StoredTranscriptionCheckpoint(audioRevisionID: multiRevision, transcriptRevisionID: nil, activeRange: audioRange,
            engineID: "test-engine", engineVersion: "1", languageIdentifiers: ["en-US"], requireLanguageRestriction: false,
            positions: [.init(sourceID: first, originalTime: 8)], finalizedSegments: firstSegments)
        try await reopened.saveTranscriptionCheckpoint(meetingID: multiID, jobID: oldJob, checkpoint: cp)
        try await reopened.fail(meetingID: multiID, jobID: oldJob, failure: .interrupted)
        let multiRunner = TranscriptJobRunner(store: reopened, diagnostics: ResumeDiagnostics())
        let partial = ResumeStoredTranscription(repository: reopened, store: reopened, processingStore: reopened, runner: multiRunner,
            transcriber: ResumeEngine(pause: false, blockingSource: second), languageDefaults: ResumeLanguages(), prepareEngine: { _ in })
        let partialJob = try await partial(meetingID: multiID, jobID: oldJob)
        var advanced: StoredTranscriptionCheckpoint?
        for _ in 0..<100 {
            advanced = try await reopened.list().first { $0.id == multiID }?.jobs.last?.resumeCheckpoint
            if advanced?.positions.first?.originalTime == 10 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(advanced?.finalizedSegments.count == 4 && advanced?.positions.first?.originalTime == 10)
        try await multiRunner.cancel(meetingID: multiID, jobID: partialJob)
        let partialStopped = await multiRunner.waitUntilStopped([partialJob], timeout: .seconds(2)); precondition(partialStopped)
        let finish = ResumeStoredTranscription(repository: reopened, store: reopened, processingStore: reopened, runner: multiRunner,
            transcriber: ResumeEngine(pause: false), languageDefaults: ResumeLanguages(), prepareEngine: { _ in })
        let finishID = try await finish(meetingID: multiID, jobID: partialJob)
        let finishStopped = await multiRunner.waitUntilStopped([finishID], timeout: .seconds(2)); precondition(finishStopped)
        let multi = try await reopened.list().first { $0.id == multiID }!
        precondition(multi.jobs.last?.state == .completed && multi.transcriptRevisions.last?.segments?.count == 8)
        precondition(Set(multi.transcriptRevisions.last!.segments!.compactMap(\.sourceID)) == Set([first, second]))
        let recoveryID = UUID()
        let recovered = Meeting(id: recoveryID, title: "incomplete recovery", createdAt: .now,
            audio: before.audio, audioRevisionID: revision,
            recordingRecovery: .init(readableChunkIDs: [], unavailable: [.init(sourceID: source, chunkID: chunk.id, range: .init(start: 3, end: 4), reason: .missing)], durableEnd: 3),
            activeRange: audioRange, transcriptRevisions: before.transcriptRevisions, jobs: before.jobs)
        try await reopened.save(recovered)
        do { _ = try await resume(meetingID: recoveryID, jobID: interrupted); fatalError("incomplete recovery resumed") }
        catch TranscriptionError.invalidInput {}
        let recoveryAfter = try await reopened.list().first(where: { $0.id == recoveryID })!
        precondition(recoveryAfter.jobs.count == recovered.jobs.count && recoveryAfter.transcriptRevisions == recovered.transcriptRevisions)
        print("Stored transcription resume checks passed")
    }
}
