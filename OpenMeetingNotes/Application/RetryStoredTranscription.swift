import Foundation

/// Reuses saved, revision-checked audio. It never starts capture or replaces a
/// previous transcript until the processing store accepts the new result.
@MainActor struct RetryStoredTranscription {
    let repository: any MeetingRepository
    let store: any ProcessingStore
    let runner: TranscriptJobRunner
    let diagnostics: any ProcessingDiagnostics
    let transcriber: any FileTranscribing
    let languageDefaults: any LanguagePreferencesStore
    let prepareEngine: @Sendable (LanguagePreferences) async throws -> Void

    func callAsFunction(meetingID: UUID, jobID: UUID) async throws {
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
        // A restart creates a fresh job and fresh staged checkpoint. It never
        // combines the old checkpoint with a potentially different engine.
        let newID = UUID()
        try await store.retry(meetingID: meetingID, jobID: jobID, newJobID: newID)
        let checkpointing = transcriber as? any CheckpointingFileTranscribing
        let collector = (store as? any TranscriptionCheckpointStore).flatMap { checkpointStore in
            checkpointing.map { engine in
                StagedTranscriptionCollector(store: checkpointStore, meeting: meeting, jobID: newID,
                    engineID: engine.checkpointEngineID, engineVersion: engine.checkpointEngineVersion,
                    languages: preferences.identifiers.isEmpty ? [Locale.current.identifier] : preferences.identifiers)
            }
        }
        do {
            try await runner.start(meetingID: meetingID, jobID: newID) {
                let output: TranscriptionOutput
                if let engine = checkpointing, let collector {
                    output = try await engine.transcribe(request, progress: { _ in }, finalized: { await collector.accept($0) })
                } else { output = try await transcriber.transcribe(request) { _ in } }
                guard output.inputRevisionID == revisionID else { throw TranscriptionError.invalidOutput }
                return TranscriptRevision(id: UUID(), sourceAudioRevisionID: revisionID, originalRange: request.activeRange,
                                          text: output.segments.map(\.text).joined(separator: " "), segments: output.segments)
            }
        } catch {
            try? await store.cancel(meetingID: meetingID, jobID: newID)
            throw error
        }
        await diagnostics.record(.retried)
    }
}
