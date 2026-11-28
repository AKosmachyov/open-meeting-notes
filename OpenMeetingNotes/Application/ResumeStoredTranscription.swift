import Foundation

enum TranscriptionResumeError: Error, Equatable { case checkpointUnavailable, checkpointIncompatible }

/// Resumes a compatible attempt per source. Each source is re-analyzed with
/// at least five seconds of overlap, and an unambiguous timed text anchor is
/// required before any combined result can become active.
@MainActor struct ResumeStoredTranscription {
    let repository: any MeetingRepository
    let store: any TranscriptionCheckpointStore
    let processingStore: any ProcessingStore
    let runner: TranscriptJobRunner
    let transcriber: any CheckpointingFileTranscribing
    let languageDefaults: any LanguagePreferencesStore
    let prepareEngine: @Sendable (LanguagePreferences) async throws -> Void

    func callAsFunction(meetingID: UUID, jobID: UUID) async throws -> UUID {
        guard let meeting = try await repository.list().first(where: { $0.id == meetingID }),
              let job = meeting.jobs.first(where: { $0.id == jobID }),
              let checkpoint = job.resumeCheckpoint else { throw TranscriptionResumeError.checkpointUnavailable }
        guard meeting.recordingSession?.state != .recording, meeting.recordingSession?.state != .paused,
              meeting.pendingRecordingChunks?.isEmpty != false else { throw ProcessingError.invalidTransition }
        guard ProcessingAudioAvailability.isComplete(meeting) else { throw TranscriptionError.invalidInput }
        let preferences = try meeting.preferredLanguages.map { try LanguagePreferences($0) } ?? languageDefaults.load()
        let languages = preferences.identifiers.isEmpty ? [Locale.current.identifier] : preferences.identifiers
        guard job.selectionRevisionID == meeting.audioSelection?.id, checkpoint.audioRevisionID == meeting.audioRevisionID,
              checkpoint.transcriptRevisionID == meeting.transcriptRevisions.last?.id,
              checkpoint.activeRange == meeting.activeRange,
              checkpoint.engineID == transcriber.checkpointEngineID,
              checkpoint.engineVersion == transcriber.checkpointEngineVersion,
              checkpoint.languageIdentifiers == languages,
              !checkpoint.requireLanguageRestriction,
              (await transcriber.capabilities()).checkpoint == .restartWithOverlap else { throw TranscriptionResumeError.checkpointIncompatible }
        let positions = checkpoint.positions
        guard !positions.isEmpty, Set(positions.map(\.sourceID)).count == positions.count,
              checkpoint.finalizedSegments.allSatisfy({ segment in
                  guard segment.isFinal, let sourceID = segment.sourceID, let range = segment.originalRange,
                        let position = positions.first(where: { $0.sourceID == sourceID }),
                        let source = meeting.audio.first(where: { $0.id == sourceID }),
                        let first = source.chunks.map(\.originalRange.start).min(),
                        let last = source.chunks.map(\.originalRange.end).max() else { return false }
                  return range.start.isFinite && range.end.isFinite && range.start >= max(first, checkpoint.activeRange?.start ?? first) &&
                      range.end >= range.start && range.end <= min(last, checkpoint.activeRange?.end ?? last) &&
                      range.end <= position.originalTime
              }),
              positions.allSatisfy({ position in
                  position.originalTime.isFinite && checkpoint.finalizedSegments.contains {
                      $0.sourceID == position.sourceID && $0.originalRange?.end == position.originalTime
                  }
              }) else { throw TranscriptionResumeError.checkpointIncompatible }
        try await prepareEngine(preferences)
        let revisionID = checkpoint.audioRevisionID
        let sources = meeting.audio.filter { !$0.chunks.isEmpty }.sorted { $0.id.uuidString < $1.id.uuidString }
        guard !sources.isEmpty else { throw TranscriptionError.invalidInput }
        let requestOptions = TranscriptionOptions(preferredLanguages: preferences.identifiers)
        let newID = UUID()
        try await store.resumeTranscription(meetingID: meetingID, jobID: jobID, newJobID: newID, expected: checkpoint)
        let accumulator = ResumedCheckpointAccumulator(store: store, meetingID: meetingID, jobID: newID, initial: checkpoint)
        do {
            try await runner.start(meetingID: meetingID, jobID: newID) {
                var combined: [TimedTranscriptSegment] = []
                for source in sources {
                    try Task.checkCancellation()
                    let chunks = source.chunks.map { TranscriptionAudioChunk(relativePath: $0.relativePath, sourceID: source.id, originalRange: $0.originalRange) }
                    guard let minimum = chunks.map(\.originalRange.start).min(), let maximum = chunks.map(\.originalRange.end).max() else { continue }
                    let start = max(minimum, meeting.activeRange?.start ?? minimum), end = min(maximum, meeting.activeRange?.end ?? maximum)
                    guard end > start else { continue }
                    let old = checkpoint.finalizedSegments.filter { $0.sourceID == source.id }.sorted { $0.originalRange!.start < $1.originalRange!.start }
                    let position = checkpoint.positions.first { $0.sourceID == source.id }?.originalTime
                    let restart: Double
                    if let position { restart = try TranscriptOverlapReconciler.restartTime(for: old, checkpoint: position, sourceStart: start) }
                    else { restart = start }
                    let request = FileTranscriptionRequest(inputRevisionID: revisionID, chunks: chunks,
                        activeRange: AudioRange(start: restart, end: end), options: requestOptions)
                    let output = try await transcriber.transcribe(request) { _ in }
                    guard output.inputRevisionID == revisionID else { throw TranscriptionError.invalidOutput }
                    let fresh = output.segments.sorted { ($0.originalRange?.start ?? .infinity) < ($1.originalRange?.start ?? .infinity) }
                    guard fresh.allSatisfy({ segment in
                        guard segment.isFinal, segment.sourceID == source.id else { return false }
                        guard let range = segment.originalRange else { return position == nil }
                        return range.start.isFinite && range.end.isFinite && range.end >= range.start &&
                            range.start >= restart - 0.1 && range.end <= end + 0.1
                    }) else { throw TranscriptionError.invalidOutput }
                    let reconciled: [TimedTranscriptSegment]
                    if let position {
                        reconciled = try TranscriptOverlapReconciler.reconcile(saved: old, resumed: fresh, restartTime: restart,
                                                                               checkpoint: position, sourceID: source.id)
                    } else { reconciled = fresh }
                    combined += reconciled
                    await accumulator.advance(sourceID: source.id, priorCount: old.count, reconciled: reconciled)
                }
                combined.sort { ($0.originalRange?.start ?? .infinity) < ($1.originalRange?.start ?? .infinity) }
                return TranscriptRevision(id: UUID(), sourceAudioRevisionID: revisionID, originalRange: meeting.activeRange,
                                          text: combined.map(\.text).joined(separator: " "), segments: combined)
            }
        } catch {
            try? await processingStore.cancel(meetingID: meetingID, jobID: newID)
            throw error
        }
        return newID
    }
}

/// Once a source has reconciled completely, extend the staged prefix. The
/// original anchor is retained, and only later finalized segments are added.
/// A second interruption can then reuse the newer durable position.
private actor ResumedCheckpointAccumulator {
    let store: any TranscriptionCheckpointStore
    let meetingID: UUID
    let jobID: UUID
    var checkpoint: StoredTranscriptionCheckpoint
    var enabled = true
    init(store: any TranscriptionCheckpointStore, meetingID: UUID, jobID: UUID, initial: StoredTranscriptionCheckpoint) {
        self.store = store; self.meetingID = meetingID; self.jobID = jobID; self.checkpoint = initial
    }
    func advance(sourceID: UUID, priorCount: Int, reconciled: [TimedTranscriptSegment]) async {
        guard enabled, reconciled.count >= priorCount else { enabled = false; return }
        let appended = Array(reconciled.dropFirst(priorCount))
        guard !appended.isEmpty else { return }
        let previous = checkpoint.positions.first(where: { $0.sourceID == sourceID })?.originalTime ?? 0
        guard appended.allSatisfy({ $0.isFinal && $0.isTimingUncertain != true && $0.sourceID == sourceID && $0.originalRange != nil }),
              appended.allSatisfy({ $0.originalRange!.start >= previous && $0.originalRange!.end >= $0.originalRange!.start }),
              let position = appended.compactMap(\.originalRange?.end).max(), position >= previous else { enabled = false; return }
        var positions = checkpoint.positions
        if let index = positions.firstIndex(where: { $0.sourceID == sourceID }) { positions[index] = .init(sourceID: sourceID, originalTime: position) }
        else { positions.append(.init(sourceID: sourceID, originalTime: position)) }
        let next = StoredTranscriptionCheckpoint(audioRevisionID: checkpoint.audioRevisionID,
            transcriptRevisionID: checkpoint.transcriptRevisionID, activeRange: checkpoint.activeRange,
            engineID: checkpoint.engineID, engineVersion: checkpoint.engineVersion,
            languageIdentifiers: checkpoint.languageIdentifiers, requireLanguageRestriction: checkpoint.requireLanguageRestriction,
            positions: positions, finalizedSegments: checkpoint.finalizedSegments + appended)
        do { try await store.saveTranscriptionCheckpoint(meetingID: meetingID, jobID: jobID, checkpoint: next); checkpoint = next }
        catch { enabled = false }
    }
}
