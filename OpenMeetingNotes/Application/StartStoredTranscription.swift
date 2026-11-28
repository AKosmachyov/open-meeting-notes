import Foundation

/// Creates a new attempt against a stable snapshot of saved audio. The store
/// publishes the result only if that input is still current at completion.
@MainActor struct StartStoredTranscription {
    let repository: any MeetingRepository
    let store: any ProcessingStore
    let runner: TranscriptJobRunner
    let transcriber: any FileTranscribing
    let languageDefaults: any LanguagePreferencesStore
    let prepareEngine: @Sendable (LanguagePreferences) async throws -> Void
    var modelName: String? = nil

    func callAsFunction(meetingID: UUID) async throws -> UUID {
        guard let meeting = try await repository.list().first(where: { $0.id == meetingID }),
              let revisionID = meeting.audioRevisionID else { throw ProcessingError.meetingNotFound }
        guard meeting.recordingSession?.state != .recording, meeting.recordingSession?.state != .paused,
              meeting.pendingRecordingChunks?.isEmpty != false else { throw ProcessingError.invalidTransition }
        guard ProcessingAudioAvailability.isComplete(meeting) else { throw TranscriptionError.invalidInput }
        let chunks = meeting.audio.flatMap { source in
            source.chunks.map { TranscriptionAudioChunk(relativePath: $0.relativePath, sourceID: source.id, originalRange: $0.originalRange) }
        }
        guard !chunks.isEmpty else { throw TranscriptionError.invalidInput }
        let preferences = try meeting.preferredLanguages.map { try LanguagePreferences($0) } ?? languageDefaults.load()
        try await prepareEngine(preferences)
        let request = FileTranscriptionRequest(inputRevisionID: revisionID, chunks: chunks, activeRange: meeting.activeRange,
                                               options: TranscriptionOptions(preferredLanguages: preferences.identifiers))
        let jobID = UUID()
        try await store.enqueue(meetingID: meetingID, job: ProcessingJob(id: jobID, state: .queued, inputRevisionID: revisionID, selectionRevisionID: meeting.audioSelection?.id, modelName: modelName))
        let reporter = TranscriptionProgressReporter(store: store, meetingID: meetingID, jobID: jobID)
        let checkpointing = transcriber as? any CheckpointingFileTranscribing
        let collector = (store as? any TranscriptionCheckpointStore).flatMap { checkpointStore in
            checkpointing.map { engine in
                StagedTranscriptionCollector(store: checkpointStore, meeting: meeting, jobID: jobID,
                    engineID: engine.checkpointEngineID, engineVersion: engine.checkpointEngineVersion,
                    languages: preferences.identifiers.isEmpty ? [Locale.current.identifier] : preferences.identifiers)
            }
        }
        do {
            try await runner.start(meetingID: meetingID, jobID: jobID) {
                let output: TranscriptionOutput
                if let engine = checkpointing, let collector {
                    output = try await engine.transcribe(request, progress: { progress in await reporter.report(progress) },
                                                         finalized: { segment in await collector.accept(segment) })
                } else {
                    output = try await transcriber.transcribe(request) { progress in await reporter.report(progress) }
                }
                guard output.inputRevisionID == revisionID else { throw TranscriptionError.invalidOutput }
                return TranscriptRevision(id: UUID(), sourceAudioRevisionID: revisionID, originalRange: request.activeRange,
                                          text: output.segments.map(\.text).joined(separator: " "), segments: output.segments)
            }
        } catch {
            try? await store.cancel(meetingID: meetingID, jobID: jobID)
            throw error
        }
        return jobID
    }
}

/// Coalesces engine updates so processing does not flood durable metadata writes.
actor TranscriptionProgressReporter {
    let store: any ProcessingStore
    let meetingID: UUID
    let jobID: UUID
    var lastFraction = 0.0
    var lastUpdate = ContinuousClock.now
    init(store: any ProcessingStore, meetingID: UUID, jobID: UUID) {
        self.store = store; self.meetingID = meetingID; self.jobID = jobID
    }
    func report(_ progress: TranscriptionProgress) async {
        guard let value = progress.fraction, value.isFinite, value >= lastFraction, value <= 1,
              value - lastFraction >= 0.05, lastUpdate.duration(to: .now) >= .milliseconds(500) else { return }
        lastFraction = value; lastUpdate = .now
        try? await store.checkpoint(meetingID: meetingID, jobID: jobID, progress: value, checkpoint: nil)
    }
}

/// Checkpoint writes are fenced by the store. If a result has unreliable
/// timing or storage is unavailable, stop advancing the checkpoint and keep
/// the last valid prefix; the active transcription still finishes normally.
actor StagedTranscriptionCollector {
    let store: any TranscriptionCheckpointStore
    let meeting: Meeting
    let jobID: UUID
    let engineID: String
    let engineVersion: String
    let languages: [String]
    var segments: [TimedTranscriptSegment] = []
    var positions: [TranscriptionSourcePosition] = []
    var enabled = true

    init(store: any TranscriptionCheckpointStore, meeting: Meeting, jobID: UUID, engineID: String, engineVersion: String, languages: [String]) {
        self.store = store; self.meeting = meeting; self.jobID = jobID
        self.engineID = engineID; self.engineVersion = engineVersion; self.languages = languages
    }
    func accept(_ segment: TimedTranscriptSegment) async {
        guard enabled, let sourceID = segment.sourceID, let range = segment.originalRange,
              range.start.isFinite, range.end.isFinite, range.end >= range.start else { enabled = false; return }
        var nextPositions = positions
        if let index = nextPositions.firstIndex(where: { $0.sourceID == sourceID }) {
            guard range.end >= nextPositions[index].originalTime else { enabled = false; return }
            nextPositions[index] = .init(sourceID: sourceID, originalTime: range.end)
        } else { nextPositions.append(.init(sourceID: sourceID, originalTime: range.end)) }
        let nextSegments = segments + [segment]
        let checkpoint = StoredTranscriptionCheckpoint(audioRevisionID: meeting.audioRevisionID!,
            transcriptRevisionID: meeting.transcriptRevisions.last?.id, activeRange: meeting.activeRange,
            engineID: engineID, engineVersion: engineVersion, languageIdentifiers: languages,
            requireLanguageRestriction: false, positions: nextPositions, finalizedSegments: nextSegments)
        do { try await store.saveTranscriptionCheckpoint(meetingID: meeting.id, jobID: jobID, checkpoint: checkpoint)
            positions = nextPositions; segments = nextSegments
        } catch { enabled = false }
    }
}
