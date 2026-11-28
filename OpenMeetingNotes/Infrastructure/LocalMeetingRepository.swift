import Foundation

/// A single atomic snapshot keeps metadata and derived results mutually consistent.
/// Calls are serialized by the actor; writes replace the snapshot only after encoding succeeds.
actor LocalMeetingRepository: MeetingRepository, MeetingEditingStore, TranscriptEditingStore, TranscriptImportStore, MeetingLanguageStore, SpeakerProfileCleanupStore, MeetingDeletionStore, AudioSelectionStore, ProcessingStore, TranscriptionCheckpointStore, DiarizationStore, SpeakerCorrectionStore, NoteGenerationStore, RecordingChunkCommitting, RecordingSessionStore {
    enum StorageError: Error, Equatable {
        case unsupportedVersion(Int)
        case invalidAudioPath
        case invalidAudioRange
        case duplicateMeetingID
        case recoveryConflict
        case deletionPending
        case profileCleanupPending
    }

    private struct Snapshot: Codable {
        var version: Int
        var meetings: [Meeting]
        var series: [MeetingSeries]
        // Retained after deletion so stale writes cannot recreate a meeting.
        var deletedMeetingIDs: [UUID]? = nil
        var pendingSpeakerProfileCleanups: [SpeakerProfileCleanup]? = nil
        var savedPeople: SavedPeopleLibrary? = nil
    }

    private struct LegacySnapshot: Decodable {
        struct LegacyMeeting: Decodable {
            var id: UUID
            var title: String
            var createdAt: Date
        }
        var version: Int
        var meetings: [LegacyMeeting]
    }

    private struct Version: Decodable { let version: Int }
    private let root: URL
    private let metadataURL: URL
    private let writeData: @Sendable (Data, URL) throws -> Void
    private var changeObservers: [UUID: AsyncStream<Void>.Continuation] = [:]

    init(root: URL, writeData: @escaping @Sendable (Data, URL) throws -> Void = { data, url in
             try data.write(to: url, options: .atomic)
         }) {
        self.root = root.standardizedFileURL
        self.metadataURL = root.appendingPathComponent("meetings.json")
        self.writeData = writeData
    }

    func list() async throws -> [Meeting] { try read().meetings.filter { $0.deletionPending != true } }
    func changes() async -> AsyncStream<Void> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        changeObservers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeChangeObserver(id) }
        }
        return stream
    }

    private func removeChangeObserver(_ id: UUID) { changeObservers[id] = nil }
    func pendingDeletions() throws -> [Meeting] { try read().meetings.filter { $0.deletionPending == true } }
    func listSeries() throws -> [MeetingSeries] { try read().series }
    func pendingSpeakerProfileCleanups() throws -> [SpeakerProfileCleanup] { try read().pendingSpeakerProfileCleanups ?? [] }
    func completeSpeakerProfileCleanup(id: UUID) throws {
        var snapshot = try read()
        guard snapshot.pendingSpeakerProfileCleanups?.contains(where: { $0.id == id }) == true else { return }
        snapshot.pendingSpeakerProfileCleanups?.removeAll { $0.id == id }
        try write(snapshot)
    }

    func save(_ meeting: Meeting) throws {
        try validate(meeting)
        var snapshot = try read()
        guard !(snapshot.deletedMeetingIDs ?? []).contains(meeting.id), meeting.deletionPending != true else { throw StorageError.deletionPending }
        if let index = snapshot.meetings.firstIndex(where: { $0.id == meeting.id }) {
            // A stale meeting snapshot must not roll back job transitions or successful results.
            // Those fields have dedicated transactional mutation paths.
            var updated = meeting
            updated.audio = snapshot.meetings[index].audio
            updated.audioRevisionID = snapshot.meetings[index].audioRevisionID
            updated.audioGaps = snapshot.meetings[index].audioGaps
            updated.recordingSession = snapshot.meetings[index].recordingSession
            updated.recordingRecovery = snapshot.meetings[index].recordingRecovery
            updated.pendingRecordingChunks = snapshot.meetings[index].pendingRecordingChunks
            updated.activeRange = snapshot.meetings[index].activeRange
            updated.audioSelection = snapshot.meetings[index].audioSelection
            updated.jobs = snapshot.meetings[index].jobs
            updated.transcriptRevisions = snapshot.meetings[index].transcriptRevisions
            updated.diarizationRevisions = snapshot.meetings[index].diarizationRevisions
            updated.diarizationJobs = snapshot.meetings[index].diarizationJobs
            updated.speakerCorrections = snapshot.meetings[index].speakerCorrections
            updated.postCallSpeakerDetection = snapshot.meetings[index].postCallSpeakerDetection
            updated.speakerNames = snapshot.meetings[index].speakerNames
            updated.speakerNamingRevisionID = snapshot.meetings[index].speakerNamingRevisionID
            updated.speakerRecognition = snapshot.meetings[index].speakerRecognition
            updated.speakerRecognitionSnapshot = snapshot.meetings[index].speakerRecognitionSnapshot
            updated.notes = snapshot.meetings[index].notes
            updated.generatedNoteRevisions = snapshot.meetings[index].generatedNoteRevisions
            updated.noteGenerationJobs = snapshot.meetings[index].noteGenerationJobs
            updated.preferredLanguages = snapshot.meetings[index].preferredLanguages
            try validate(updated)
            try validateDeletionConflicts(updated, snapshot: snapshot)
            snapshot.meetings[index] = updated
        } else {
            try validateDeletionConflicts(meeting, snapshot: snapshot)
            snapshot.meetings.append(meeting)
        }
        try write(snapshot)
    }

    /// Mark before removing files, so a crash leaves a resumable deletion and
    /// no stale processing result can commit or recreate the meeting.
    func beginDeletion(meetingID: UUID) throws -> [UUID] {
        var snapshot = try read()
        guard let index = snapshot.meetings.firstIndex(where: { $0.id == meetingID }) else { throw ProcessingError.meetingNotFound }
        var meeting = snapshot.meetings[index]
        if meeting.deletionPending == true {
            return meeting.jobs.filter { $0.state == .cancelled }.map(\.id) +
                (meeting.diarizationJobs ?? []).filter { $0.state == .cancelled }.map(\.id) +
                (meeting.noteGenerationJobs ?? []).filter { $0.state == .cancelled }.map(\.id)
        }
        if let session = meeting.recordingSession, session.state == .recording || session.state == .paused {
            throw MeetingDeletionError.activeRecording
        }
        try validateDeletionOwnership(meeting, snapshot: snapshot)
        let activeJobs = meeting.jobs.filter { $0.state == .queued || $0.state == .running }.map(\.id) +
            (meeting.diarizationJobs ?? []).filter { $0.state == .queued || $0.state == .running }.map(\.id) +
            (meeting.noteGenerationJobs ?? []).filter { $0.state == .queued || $0.state == .running }.map(\.id)
        for index in meeting.jobs.indices where activeJobs.contains(meeting.jobs[index].id) {
            meeting.jobs[index].state = .cancelled
        }
        if var jobs = meeting.diarizationJobs {
            for index in jobs.indices where activeJobs.contains(jobs[index].id) { jobs[index].state = .cancelled }
            meeting.diarizationJobs = jobs
        }
        if var jobs = meeting.noteGenerationJobs {
            for index in jobs.indices where activeJobs.contains(jobs[index].id) { jobs[index].state = .cancelled }
            meeting.noteGenerationJobs = jobs
        }
        meeting.deletionPending = true
        snapshot.meetings[index] = meeting
        if !(snapshot.deletedMeetingIDs ?? []).contains(meetingID) {
            snapshot.deletedMeetingIDs = (snapshot.deletedMeetingIDs ?? []) + [meetingID]
        }
        try write(snapshot)
        return activeJobs
    }

    /// Only call after owned-file cleanup succeeds. The deleted ID remains
    /// durable and blocks a stale save from resurrecting the meeting.
    func completeDeletion(meetingID: UUID) throws {
        var snapshot = try read()
        guard let index = snapshot.meetings.firstIndex(where: { $0.id == meetingID }) else {
            if (snapshot.deletedMeetingIDs ?? []).contains(meetingID) { return }
            throw ProcessingError.meetingNotFound
        }
        guard snapshot.meetings[index].deletionPending == true else { throw StorageError.deletionPending }
        snapshot.meetings.remove(at: index)
        try write(snapshot)
    }

    func renameMeeting(id: UUID, title: String) throws {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 200 else { throw MeetingEditingError.invalidTitle }
        try mutateMeeting(id) { meeting in meeting.title = trimmed }
    }

    func setMeetingLanguages(id: UUID, override: [String]?) throws {
        let normalized = try override.map { try LanguagePreferences($0).identifiers }
        try mutateMeeting(id) { meeting in meeting.preferredLanguages = normalized }
    }

    func saveSeries(_ series: MeetingSeries) throws {
        try SeriesValidation.validate(series)
        let title = series.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let languages = try series.preferredLanguages.map { try LanguagePreferences($0).identifiers }
        var normalized = series; normalized.title = title; normalized.preferredLanguages = languages
        normalized.participants = series.participants.map { Participant(id: $0.id, name: $0.name.trimmingCharacters(in: .whitespacesAndNewlines)) }
        var snapshot = try read()
        guard !(snapshot.pendingSpeakerProfileCleanups ?? []).contains(where: { $0.seriesID == series.id }) else { throw StorageError.profileCleanupPending }
        if let index = snapshot.series.firstIndex(where: { $0.id == series.id }) {
            let retained = Set(normalized.participants.map(\.id))
            let removed = snapshot.series[index].participants.filter { !retained.contains($0.id) }
            if !removed.isEmpty {
                snapshot.pendingSpeakerProfileCleanups = (snapshot.pendingSpeakerProfileCleanups ?? []) + removed.map {
                    SpeakerProfileCleanup(id: UUID(), seriesID: series.id, participantID: $0.id)
                }
            }
            snapshot.series[index] = normalized
        } else {
            snapshot.series.append(normalized)
        }
        try write(snapshot)
    }

    func deleteSeries(id: UUID) throws {
        var snapshot = try read()
        guard snapshot.series.contains(where: { $0.id == id }) else { throw SeriesError.notFound }
        guard !(snapshot.pendingSpeakerProfileCleanups ?? []).contains(where: { $0.seriesID == id }) else { throw StorageError.profileCleanupPending }
        snapshot.series.removeAll { $0.id == id }
        snapshot.pendingSpeakerProfileCleanups = (snapshot.pendingSpeakerProfileCleanups ?? []) + [SpeakerProfileCleanup(id: UUID(), seriesID: id, participantID: nil)]
        // Historical meetings retain their series identifier and snapshots.
        try write(snapshot)
    }

    func createOccurrence(seriesID: UUID, meetingID: UUID, audioRevisionID: UUID, audio: [AudioSource]) throws {
        try createOccurrence(seriesID: seriesID, meetingID: meetingID, audioRevisionID: audioRevisionID, audio: audio, languageOverride: nil)
    }

    func createOccurrence(seriesID: UUID, meetingID: UUID, audioRevisionID: UUID, audio: [AudioSource], languageOverride: [String]?) throws {
        var snapshot = try read()
        guard let series = snapshot.series.first(where: { $0.id == seriesID }) else { throw SeriesError.notFound }
        guard !snapshot.meetings.contains(where: { $0.id == meetingID }), !(snapshot.deletedMeetingIDs ?? []).contains(meetingID) else { throw StorageError.duplicateMeetingID }
        let meeting = Meeting(id: meetingID, title: series.title, createdAt: .now, audio: audio,
            audioRevisionID: audioRevisionID, seriesID: series.id, participants: series.participants,
            preferredLanguages: try languageOverride.map { try LanguagePreferences($0).identifiers } ?? series.preferredLanguages)
        try validate(meeting); try validateDeletionConflicts(meeting, snapshot: snapshot)
        snapshot.meetings.append(meeting); try write(snapshot)
    }

    /// Audio revisions are changed by compare-and-swap, never by a stale metadata save.
    func replaceAudio(meetingID: UUID, expectedRevisionID: UUID?, newRevisionID: UUID,
                      sources: [AudioSource], activeRange: AudioRange?) throws {
        try mutateMeeting(meetingID) { meeting in
            guard meeting.audioRevisionID == expectedRevisionID, newRevisionID != expectedRevisionID,
                  meeting.pendingRecordingChunks?.isEmpty != false else { throw ProcessingError.staleInput }
            meeting.audio = sources
            meeting.audioRevisionID = newRevisionID
            meeting.activeRange = activeRange
            meeting.audioSelection = AudioSelectionRevision(id: UUID(), sourceAudioRevisionID: newRevisionID, range: activeRange, createdAt: .now)
            for index in meeting.notes.indices { meeting.notes[index].isStale = true }
        }
    }

    func setAudioSelection(meetingID: UUID, expectedSelectionID: UUID?, expectedAudioID: UUID, range: AudioRange?) throws -> UUID {
        let selectionID = UUID()
        try mutateMeeting(meetingID) { meeting in
            guard meeting.audioRevisionID == expectedAudioID else { throw AudioSelectionError.unavailable }
            guard meeting.audioSelection?.id == expectedSelectionID else { throw AudioSelectionError.staleSelection }
            guard meeting.recordingSession?.state != .recording, meeting.recordingSession?.state != .paused,
                  meeting.pendingRecordingChunks?.isEmpty != false else { throw AudioSelectionError.activeRecording }
            let duration = max(meeting.recordingSession?.activeDuration ?? 0, meeting.audio.flatMap(\.chunks).map(\.originalRange.end).max() ?? 0)
            guard duration.isFinite, duration > 0 else { throw AudioSelectionError.unavailable }
            if let range {
                guard range.start.isFinite, range.end.isFinite, range.start >= 0, range.end > range.start, range.end <= duration else { throw AudioSelectionError.invalidRange }
            }
            // Cancel in-flight jobs even if the range is later restored; this
            // prevents an old result from publishing after an ABA selection.
            for index in meeting.jobs.indices where meeting.jobs[index].state == .queued || meeting.jobs[index].state == .running {
                meeting.jobs[index].state = .cancelled
            }
            if var jobs = meeting.diarizationJobs {
                for index in jobs.indices where jobs[index].state == .queued || jobs[index].state == .running { jobs[index].state = .cancelled }
                meeting.diarizationJobs = jobs
            }
            meeting.activeRange = range
            meeting.audioSelection = AudioSelectionRevision(id: selectionID, sourceAudioRevisionID: expectedAudioID, range: range, createdAt: .now)
            for index in meeting.notes.indices { meeting.notes[index].isStale = true }
        }
        return selectionID
    }

    /// Persist source and timeline before promoting the audio file. A crash
    /// can then reconcile the final file without inferring timestamps.
    func prepareRecordingChunk(meetingID: UUID, revisionID: UUID, pending: PendingRecordingChunk) throws {
        _ = try checkedAudioURL(pending.chunk.relativePath)
        let expectedPath = "\(meetingID.uuidString)/\(pending.sourceID.uuidString)/\(pending.chunk.id.uuidString).caf"
        guard pending.chunk.relativePath == expectedPath else { throw StorageError.invalidAudioPath }
        try mutateMeeting(meetingID) { meeting in
            guard meeting.audioRevisionID == revisionID else { throw ProcessingError.staleInput }
            guard pending.gaps.allSatisfy({ $0.sourceID == pending.sourceID }),
                  !meeting.audio.flatMap(\.chunks).contains(where: { $0.id == pending.chunk.id }),
                  !(meeting.pendingRecordingChunks ?? []).contains(where: { $0.sourceID == pending.sourceID || $0.chunk.id == pending.chunk.id }) else {
                throw StorageError.invalidAudioRange
            }
            if let source = meeting.audio.first(where: { $0.id == pending.sourceID }) {
                guard source.kind == pending.sourceKind,
                      source.chunks.last.map({ $0.originalRange.end <= pending.chunk.originalRange.start + 0.000001 }) ?? true else {
                    throw StorageError.invalidAudioRange
                }
            } else {
                meeting.audio.append(AudioSource(id: pending.sourceID, kind: pending.sourceKind, chunks: []))
            }
            meeting.pendingRecordingChunks = (meeting.pendingRecordingChunks ?? []) + [pending]
        }
    }

    /// Commits a completed, app-owned chunk and its preceding source-specific gaps atomically.
    func appendRecordingChunk(meetingID: UUID, revisionID: UUID, sourceID: UUID,
                              sourceKind: String, chunk: AudioChunk, gaps: [AudioGap]) throws {
        guard try audioURL(for: chunk.relativePath) != nil else { throw StorageError.invalidAudioPath }
        try mutateMeeting(meetingID) { meeting in
            guard meeting.audioRevisionID == revisionID else { throw ProcessingError.staleInput }
            guard gaps.allSatisfy({ $0.sourceID == sourceID }) else { throw StorageError.invalidAudioRange }
            if let pending = meeting.pendingRecordingChunks?.first(where: { $0.sourceID == sourceID }) {
                guard pending.sourceKind == sourceKind, pending.chunk == chunk, pending.gaps == gaps else { throw StorageError.invalidAudioRange }
                meeting.pendingRecordingChunks?.removeAll(where: { $0.sourceID == sourceID })
            }
            if let index = meeting.audio.firstIndex(where: { $0.id == sourceID }) {
                guard meeting.audio[index].kind == sourceKind,
                      !meeting.audio[index].chunks.contains(where: { $0.id == chunk.id }),
                      meeting.audio[index].chunks.last.map({ $0.originalRange.end <= chunk.originalRange.start + 0.000001 }) ?? true else { throw StorageError.invalidAudioRange }
                meeting.audio[index].chunks.append(chunk)
            } else {
                meeting.audio.append(AudioSource(id: sourceID, kind: sourceKind, chunks: [chunk]))
            }
            meeting.audioGaps = (meeting.audioGaps ?? []) + gaps
        }
    }

    func appendRecordingGaps(meetingID: UUID, revisionID: UUID, sourceID: UUID,
                             sourceKind: String, gaps: [AudioGap]) throws {
        guard !gaps.isEmpty, gaps.allSatisfy({ $0.sourceID == sourceID }) else { throw StorageError.invalidAudioRange }
        try mutateMeeting(meetingID) { meeting in
            guard meeting.audioRevisionID == revisionID else { throw ProcessingError.staleInput }
            if let existing = meeting.audio.first(where: { $0.id == sourceID }) {
                guard existing.kind == sourceKind else { throw StorageError.invalidAudioRange }
            } else {
                meeting.audio.append(AudioSource(id: sourceID, kind: sourceKind, chunks: []))
            }
            meeting.audioGaps = (meeting.audioGaps ?? []) + gaps
        }
    }

    /// Atomically records an inspection of exactly the snapshot that was
    /// validated. Audio references and files remain untouched, including bad
    /// chunks, so the original data can be inspected or repaired later.
    func commitRecovery(_ plan: RecordingRecoveryPlan, expected: Meeting) throws {
        try mutateMeeting(plan.meetingID, checkExistingAudioPaths: false) { meeting in
            guard meeting.id == expected.id, meeting.audioRevisionID == plan.revisionID,
                  meeting.audioRevisionID == expected.audioRevisionID,
                  meeting.audio == expected.audio, meeting.audioGaps == expected.audioGaps,
                  meeting.pendingRecordingChunks == expected.pendingRecordingChunks,
                  meeting.recordingSession == expected.recordingSession,
                  meeting.recordingRecovery == nil, let session = meeting.recordingSession,
                  session.state == .recording || session.state == .paused ||
                    (session.state == .failed && meeting.pendingRecordingChunks?.isEmpty == false) else { throw StorageError.recoveryConflict }
            let ids = meeting.audio.flatMap { $0.chunks.map(\.id) } + (meeting.pendingRecordingChunks ?? []).map { $0.chunk.id }
            let reported = plan.readableChunkIDs + plan.unavailable.map(\.chunkID)
            guard ids.count == reported.count, Set(ids) == Set(reported), Set(reported).count == reported.count,
                  plan.durableEnd.isFinite, plan.durableEnd >= 0 else { throw StorageError.recoveryConflict }
            var availability = Dictionary(uniqueKeysWithValues: plan.readableChunkIDs.map { ($0, RecoveryChunkAvailability.readable) })
            for item in plan.unavailable { availability[item.chunkID] = item.reason }
            guard (try? RecordingRecoveryPlan.make(meeting: meeting, availability: availability)) == plan else {
                throw StorageError.recoveryConflict
            }
            // Attach only validated final files. Missing/corrupt intents stay
            // preserved for inspection; no original audio is deleted.
            for pending in meeting.pendingRecordingChunks ?? [] where plan.readableChunkIDs.contains(pending.chunk.id) {
                guard try audioURL(for: pending.chunk.relativePath) != nil else { throw StorageError.recoveryConflict }
                if let index = meeting.audio.firstIndex(where: { $0.id == pending.sourceID }) {
                    guard meeting.audio[index].kind == pending.sourceKind,
                          meeting.audio[index].chunks.last.map({ $0.originalRange.end <= pending.chunk.originalRange.start + 0.000001 }) ?? true else { throw StorageError.recoveryConflict }
                    meeting.audio[index].chunks.append(pending.chunk)
                } else {
                    meeting.audio.append(AudioSource(id: pending.sourceID, kind: pending.sourceKind, chunks: [pending.chunk]))
                }
                meeting.audioGaps = (meeting.audioGaps ?? []) + pending.gaps
                meeting.pendingRecordingChunks?.removeAll(where: { $0.chunk.id == pending.chunk.id })
            }
            meeting.recordingRecovery = RecordingRecoveryMetadata(readableChunkIDs: plan.readableChunkIDs,
                unavailable: plan.unavailable, durableEnd: plan.durableEnd)
            meeting.recordingSession = RecordingSessionMetadata(state: .failed,
                activeDuration: max(session.activeDuration, plan.durableEnd))
        }
    }

    /// Session metadata is revision-checked and cannot be rolled back by a
    /// stale meeting edit. Terminal states may only be repeated idempotently.
    func updateRecordingSession(meetingID: UUID, revisionID: UUID,
                                state: PersistedRecordingState, activeDuration: Double) throws {
        guard activeDuration.isFinite, activeDuration >= 0 else { throw RecordingSessionStoreError.invalidDuration }
        try mutateMeeting(meetingID) { meeting in
            guard meeting.audioRevisionID == revisionID else { throw ProcessingError.staleInput }
            if let previous = meeting.recordingSession {
                guard activeDuration >= previous.activeDuration else { throw RecordingSessionStoreError.invalidDuration }
                let allowed: Bool
                switch (previous.state, state) {
                case (.recording, .recording), (.recording, .paused), (.recording, .finished), (.recording, .failed),
                     (.paused, .paused), (.paused, .recording), (.paused, .finished), (.paused, .failed): allowed = true
                case (.finished, .finished), (.failed, .failed): allowed = activeDuration == previous.activeDuration
                default: allowed = false
                }
                guard allowed else { throw RecordingSessionStoreError.invalidTransition }
            } else if state != .recording {
                throw RecordingSessionStoreError.invalidTransition
            }
            meeting.recordingSession = RecordingSessionMetadata(state: state, activeDuration: activeDuration)
        }
    }

    /// A manual edit is an immutable revision and compare-and-swap against the
    /// active transcript. Prior text and its provenance remain recoverable.
    func editTranscript(meetingID: UUID, expectedRevisionID: UUID, edit: TranscriptEdit) throws -> UUID {
        var resultID = expectedRevisionID
        try mutateMeeting(meetingID) { meeting in
            guard let previous = meeting.transcriptRevisions.last else { throw TranscriptEditingError.transcriptNotFound }
            guard previous.id == expectedRevisionID else { throw TranscriptEditingError.staleRevision }
            let revisedText: String
            let revisedSegments: [TimedTranscriptSegment]?
            switch edit {
            case .wholeText(let text):
                guard previous.segments?.isEmpty != false else { throw TranscriptEditingError.invalidEdit }
                revisedText = text; revisedSegments = previous.segments
            case .segments(let edits):
                guard let segments = previous.segments, !segments.isEmpty,
                      edits.count == segments.count,
                      zip(edits, segments).allSatisfy({ $0.segmentID == $1.id }),
                      Set(edits.map(\.segmentID)).count == edits.count else { throw TranscriptEditingError.invalidEdit }
                revisedSegments = zip(segments, edits).map { segment, change in
                    TimedTranscriptSegment(id: segment.id, text: change.text, originalRange: segment.originalRange,
                        language: segment.language, sourceID: segment.sourceID, isFinal: segment.isFinal,
                        isTimingUncertain: segment.text == change.text ? segment.isTimingUncertain : true,
                        unverifiedSpeakerLabel: change.updatesSpeakerLabel ? change.speakerLabel : segment.unverifiedSpeakerLabel)
                }
                revisedText = zip(segments, edits).allSatisfy({ $0.text == $1.text })
                    ? previous.text : revisedSegments!.map(\.text).joined(separator: " ")
            }
            guard revisedText != previous.text || revisedSegments != previous.segments else { return }
            resultID = UUID()
            meeting.transcriptRevisions.append(TranscriptRevision(id: resultID, sourceAudioRevisionID: previous.sourceAudioRevisionID,
                originalRange: previous.originalRange, text: revisedText, segments: revisedSegments, origin: .manual,
                parentRevisionID: previous.id, createdAt: .now, provenance: previous.provenance))
            if var jobs = meeting.noteGenerationJobs {
                for index in jobs.indices where jobs[index].state == .queued || jobs[index].state == .running { jobs[index].state = .cancelled }
                meeting.noteGenerationJobs = jobs
            }
            for index in meeting.notes.indices where meeting.notes[index].transcriptRevisionID != resultID {
                meeting.notes[index].isStale = true
            }
        }
        return resultID
    }

    func importTranscript(meetingID: UUID, expectedAudioID: UUID, expectedSelectionID: UUID?,
                          expectedTranscriptID: UUID?, imported: ImportedTranscript) throws -> UUID {
        let id = UUID()
        try mutateMeeting(meetingID) { meeting in
            guard meeting.audioRevisionID == expectedAudioID, meeting.audioSelection?.id == expectedSelectionID,
                  meeting.transcriptRevisions.last?.id == expectedTranscriptID else { throw ProcessingError.staleInput }
            guard meeting.recordingSession?.state != .recording, meeting.recordingSession?.state != .paused,
                  meeting.pendingRecordingChunks?.isEmpty != false else { throw ProcessingError.invalidTransition }
            guard !imported.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw TranscriptImportError.invalidFormat }
            if let segments = imported.segments {
                let duration = max(meeting.recordingSession?.activeDuration ?? 0, meeting.audio.flatMap(\.chunks).map(\.originalRange.end).max() ?? 0)
                guard !segments.isEmpty, segments.count <= TranscriptImport.maximumCues,
                      Set(segments.map(\.id)).count == segments.count,
                      segments.allSatisfy({ segment in
                          guard segment.sourceID == nil, let range = segment.originalRange,
                                range.start.isFinite, range.end.isFinite, range.start >= 0, range.end > range.start, range.end <= duration else { return false }
                          return meeting.activeRange.map { range.start >= $0.start && range.end <= $0.end } ?? true
                      }) else { throw TranscriptImportError.invalidTiming }
            }
            for index in meeting.jobs.indices where meeting.jobs[index].state == .queued || meeting.jobs[index].state == .running { meeting.jobs[index].state = .cancelled }
            if var jobs = meeting.noteGenerationJobs {
                for index in jobs.indices where jobs[index].state == .queued || jobs[index].state == .running { jobs[index].state = .cancelled }
                meeting.noteGenerationJobs = jobs
            }
            meeting.transcriptRevisions.append(.init(id: id, sourceAudioRevisionID: expectedAudioID, originalRange: meeting.activeRange,
                text: imported.text, segments: imported.segments, origin: .imported, parentRevisionID: expectedTranscriptID, createdAt: .now))
            for index in meeting.notes.indices { meeting.notes[index].isStale = true }
        }
        return id
    }

    /// Called once under the exclusive startup lease. No in-process job can
    /// still be running after a previous owner exited; keep its prior result
    /// intact and make the interrupted attempt available for explicit retry.
    func recoverInterruptedProcessing() throws {
        var snapshot = try read()
        var changed = false
        for meetingIndex in snapshot.meetings.indices where snapshot.meetings[meetingIndex].deletionPending != true {
            for jobIndex in snapshot.meetings[meetingIndex].jobs.indices {
                let state = snapshot.meetings[meetingIndex].jobs[jobIndex].state
                if state == .queued || state == .running {
                    snapshot.meetings[meetingIndex].jobs[jobIndex].state = .failed
                    snapshot.meetings[meetingIndex].jobs[jobIndex].failure = .interrupted
                    changed = true
                }
            }
            if var jobs = snapshot.meetings[meetingIndex].diarizationJobs {
                for index in jobs.indices where jobs[index].state == .queued || jobs[index].state == .running {
                    jobs[index].state = .failed; jobs[index].failure = .interrupted; changed = true
                }
                snapshot.meetings[meetingIndex].diarizationJobs = jobs
            }
            if var jobs = snapshot.meetings[meetingIndex].noteGenerationJobs {
                for index in jobs.indices where jobs[index].state == .queued || jobs[index].state == .running { jobs[index].state = .failed; changed = true }
                snapshot.meetings[meetingIndex].noteGenerationJobs = jobs
            }
        }
        if changed { try write(snapshot) }
    }

    func correctSpeakers(meetingID: UUID, diarizationRevisionID: UUID, expectedRevisionID: UUID?, correction: SpeakerCorrection) throws -> UUID {
        let newID = UUID()
        try mutateMeeting(meetingID) { meeting in
            guard let diarization = meeting.diarizationRevisions?.last, diarization.id == diarizationRevisionID,
                  diarization.sourceAudioRevisionID == meeting.audioRevisionID else { throw SpeakerCorrectionError.missingDiarization }
            let previous = (meeting.speakerCorrections ?? []).last { $0.diarizationRevisionID == diarization.id }
            guard previous?.id == expectedRevisionID else { throw SpeakerCorrectionError.staleRevision }
            let base = previous ?? SpeakerCorrectionPolicy.initial(diarization, transcriptID: meeting.transcriptRevisions.last?.id)
            var next = SpeakerCorrectionRevision(id: newID, diarizationRevisionID: diarization.id,
                transcriptRevisionID: previous == nil || correction == .confirmReview ? meeting.transcriptRevisions.last?.id : previous!.transcriptRevisionID,
                parentRevisionID: previous?.id,
                createdAt: .now, labels: base.labels, assignments: base.assignments)
            next.audioSelectionRevisionID = previous == nil || correction == .confirmReview ? meeting.audioSelection?.id : previous!.audioSelectionRevisionID
            try SpeakerCorrectionPolicy.apply(correction, to: &next, diarization: diarization, participants: meeting.participants)
            meeting.speakerCorrections = (meeting.speakerCorrections ?? []) + [next]
            for index in meeting.notes.indices { meeting.notes[index].isStale = true }
        }
        return newID
    }

    func enqueueNote(meetingID: UUID, job: NoteGenerationJob) throws {
        try mutateMeeting(meetingID) { meeting in
            let request = try NoteValidation.request(meeting: meeting)
            guard job.state == .queued, job.transcriptRevisionID == request.transcriptRevisionID,
                  job.speakerStateID == NoteValidation.speakerStateID(meeting: meeting),
                  !(meeting.noteGenerationJobs ?? []).contains(where: { $0.id == job.id }),
                  !meeting.jobs.contains(where: { $0.id == job.id }), !(meeting.diarizationJobs ?? []).contains(where: { $0.id == job.id }) else { throw ProcessingError.staleInput }
            let config = ProviderConfiguration(id: job.providerID, name: job.providerName, kind: .openAICompatible,
                baseURL: job.destination, model: job.model, credentialID: UUID())
            try ProviderEndpoint.validate(config)
            meeting.noteGenerationJobs = (meeting.noteGenerationJobs ?? []) + [job]
        }
    }
    func startNote(meetingID: UUID, jobID: UUID) throws {
        try mutateNoteJob(meetingID, jobID) { job, meeting in
            guard job.state == .queued, job.transcriptRevisionID == meeting.transcriptRevisions.last?.id,
                  job.speakerStateID == NoteValidation.speakerStateID(meeting: meeting) else { throw ProcessingError.staleInput }
            job.state = .running
        }
    }
    func cancelNote(meetingID: UUID, jobID: UUID) throws {
        try mutateNoteJob(meetingID, jobID) { job, _ in
            guard job.state == .queued || job.state == .running else { throw ProcessingError.invalidTransition }; job.state = .cancelled
        }
    }
    func failNote(meetingID: UUID, jobID: UUID) throws {
        try mutateNoteJob(meetingID, jobID) { job, _ in
            guard job.state == .running else { throw ProcessingError.invalidTransition }; job.state = .failed
        }
    }
    func completeNote(meetingID: UUID, jobID: UUID, draft: NoteDraft) throws {
        try mutateMeeting(meetingID) { meeting in
            var jobs = meeting.noteGenerationJobs ?? []
            guard let index = jobs.firstIndex(where: { $0.id == jobID }), jobs[index].state == .running else { throw ProcessingError.invalidTransition }
            let job = jobs[index], request = try NoteValidation.request(meeting: meeting)
            guard job.transcriptRevisionID == request.transcriptRevisionID,
                  job.speakerStateID == NoteValidation.speakerStateID(meeting: meeting),
                  !jobs.dropFirst(index + 1).contains(where: { $0.transcriptRevisionID == job.transcriptRevisionID }) else { throw ProcessingError.staleInput }
            guard draft.actions.allSatisfy({ $0.isCompleted != true }) else { throw NoteGenerationError.invalidResponse }
            try NoteValidation.validate(draft, request: request)
            var revision = GeneratedNoteRevision(id: UUID(), jobID: job.id, transcriptRevisionID: job.transcriptRevisionID,
                providerName: job.providerName, model: job.model,
                destination: job.destination, createdAt: .now, draft: draft)
            revision.speakerStateID = job.speakerStateID
            revision.template = job.template
            meeting.generatedNoteRevisions = [revision]
            jobs[index].state = .completed; meeting.noteGenerationJobs = jobs
        }
    }
    func editGeneratedNote(meetingID: UUID, expectedRevisionID: UUID, edit: NoteEdit) throws -> UUID {
        let id = UUID()
        try mutateMeeting(meetingID) { meeting in
            guard let previous = meeting.generatedNoteRevisions?.last, previous.id == expectedRevisionID else { throw NoteEditingError.staleRevision }
            let request = try NoteValidation.request(meeting: meeting)
            guard previous.transcriptRevisionID == request.transcriptRevisionID,
                  previous.speakerStateID == NoteValidation.speakerStateID(meeting: meeting) else { throw NoteEditingError.staleRevision }
            var draft: NoteDraft
            switch edit {
            case .replaceDraft(let replacement):
                guard replacement.summary.count == previous.draft.summary.count, replacement.decisions.count == previous.draft.decisions.count,
                      replacement.actions.count == previous.draft.actions.count,
                      zip(replacement.summary, previous.draft.summary).allSatisfy({ $0.evidence == $1.evidence }),
                      zip(replacement.decisions, previous.draft.decisions).allSatisfy({ $0.evidence == $1.evidence }),
                      zip(replacement.actions, previous.draft.actions).allSatisfy({ $0.evidence == $1.evidence }) else { throw NoteEditingError.invalidEdit }
                draft = replacement
            case let .setActionCompleted(index, completed):
                guard previous.draft.actions.indices.contains(index) else { throw NoteEditingError.invalidEdit }
                var actions = previous.draft.actions; actions[index].isCompleted = completed
                draft = NoteDraft(summary: previous.draft.summary, decisions: previous.draft.decisions, actions: actions)
            }
            draft.reportedCostUSD = previous.draft.reportedCostUSD
            do { try NoteValidation.validate(draft, request: request) } catch { throw NoteEditingError.invalidEdit }
            var next = GeneratedNoteRevision(id: id, jobID: previous.jobID, transcriptRevisionID: previous.transcriptRevisionID,
                providerName: previous.providerName, model: previous.model,
                destination: previous.destination, createdAt: .now, draft: draft)
            next.speakerStateID = previous.speakerStateID
            next.template = previous.template
            meeting.generatedNoteRevisions = [next]
        }
        return id
    }
    private func mutateNoteJob(_ meetingID: UUID, _ jobID: UUID, _ change: (inout NoteGenerationJob, Meeting) throws -> Void) throws {
        try mutateMeeting(meetingID) { meeting in
            var jobs = meeting.noteGenerationJobs ?? []
            guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { throw ProcessingError.jobNotFound }
            var job = jobs[index]; try change(&job, meeting); jobs[index] = job; meeting.noteGenerationJobs = jobs
        }
    }

    func enqueueDiarization(meetingID: UUID, job: DiarizationJob) throws {
        try mutateMeeting(meetingID) { meeting in
            guard job.state == .queued, !(meeting.diarizationJobs ?? []).contains(where: { $0.id == job.id }),
                  !meeting.jobs.contains(where: { $0.id == job.id }),
                  !job.provenance.modelID.isEmpty, !job.provenance.modelVersion.isEmpty,
                  !job.provenance.runtimeVersion.isEmpty else { throw ProcessingError.invalidTransition }
            guard meeting.audioRevisionID == job.inputRevisionID, meeting.activeRange == job.originalRange,
                  meeting.audioSelection?.id == job.selectionRevisionID else { throw ProcessingError.staleInput }
            guard meeting.recordingSession?.state != .recording, meeting.recordingSession?.state != .paused,
                  meeting.pendingRecordingChunks?.isEmpty != false,
                  meeting.audio.contains(where: { !$0.chunks.isEmpty }) else { throw ProcessingError.invalidTransition }
            meeting.diarizationJobs = (meeting.diarizationJobs ?? []) + [job]
        }
    }

    func startDiarization(meetingID: UUID, jobID: UUID) throws {
        try mutateDiarizationJob(meetingID, jobID) { job, meeting in
            guard job.state == .queued else { throw ProcessingError.invalidTransition }
            guard job.inputRevisionID == meeting.audioRevisionID, job.originalRange == meeting.activeRange,
                  job.selectionRevisionID == meeting.audioSelection?.id else { throw ProcessingError.staleInput }
            job.state = .running
        }
    }
    func cancelDiarization(meetingID: UUID, jobID: UUID) throws {
        try mutateDiarizationJob(meetingID, jobID) { job, _ in
            guard job.state == .queued || job.state == .running else { throw ProcessingError.invalidTransition }
            job.state = .cancelled
        }
    }
    func failDiarization(meetingID: UUID, jobID: UUID, failure: ProcessingFailure) throws {
        try mutateDiarizationJob(meetingID, jobID) { job, _ in
            guard job.state == .running else { throw ProcessingError.invalidTransition }
            job.state = .failed; job.failure = failure
        }
    }
    func completeDiarization(meetingID: UUID, jobID: UUID, revision: DiarizationRevision) throws {
        try mutateMeeting(meetingID) { meeting in
            var jobs = meeting.diarizationJobs ?? []
            guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { throw ProcessingError.jobNotFound }
            let job = jobs[index]
            guard job.state == .running else { throw ProcessingError.invalidTransition }
            guard meeting.audioRevisionID == job.inputRevisionID, job.originalRange == meeting.activeRange, job.selectionRevisionID == meeting.audioSelection?.id,
                  revision.sourceAudioRevisionID == job.inputRevisionID, revision.originalRange == job.originalRange,
                  revision.provenance == job.provenance else { throw ProcessingError.staleInput }
            guard !jobs.dropFirst(index + 1).contains(where: { $0.inputRevisionID == job.inputRevisionID }),
                  !(meeting.diarizationRevisions ?? []).contains(where: { $0.id == revision.id }),
                  Set(revision.turns.map(\.id)).count == revision.turns.count else { throw ProcessingError.invalidTransition }
            var labelSources: [UUID: UUID] = [:]
            for turn in revision.turns {
                let range = turn.originalRange
                guard range.start.isFinite, range.end.isFinite, range.start >= 0, range.end > range.start,
                      let source = meeting.audio.first(where: { $0.id == turn.sourceID }),
                      job.originalRange.map({ range.start >= $0.start && range.end <= $0.end }) ?? true else { throw DiarizationError.invalidOutput }
                if let speakerID = turn.speakerID {
                    guard labelSources[speakerID].map({ $0 == turn.sourceID }) ?? true else { throw DiarizationError.invalidOutput }
                    labelSources[speakerID] = turn.sourceID
                }
                // A turn cannot claim speech in an unrecorded gap. Chunks may
                // meet at boundaries, including the normal five-second split.
                var covered = range.start
                for chunk in source.chunks.sorted(by: { $0.originalRange.start < $1.originalRange.start }) {
                    let span = chunk.originalRange
                    if span.end <= covered { continue }
                    if span.start > covered + 0.000_001 { break }
                    covered = max(covered, span.end)
                    if covered >= range.end - 0.000_001 { break }
                }
                guard covered >= range.end - 0.000_001 else { throw DiarizationError.invalidOutput }
            }
            // Preserve explicit names on their original transcript speech before
            // replacing the model's temporary speaker IDs. Never freeze automatic matches.
            if var transcript = meeting.transcriptRevisions.last, let segments = transcript.segments {
                let resolver = TranscriptSpeakerIndex(meeting: meeting)
                let manual = (meeting.speakerNames ?? []).filter { $0.audioRevisionID == meeting.audioRevisionID }
                let corrections = meeting.speakerCorrections?.last(where: { $0.diarizationRevisionID == meeting.diarizationRevisions?.last?.id })
                let preserved = segments.map { segment -> TimedTranscriptSegment in
                    let reference = resolver.reference(for: segment)
                    let explicit = manual.contains { $0.reference == reference }
                        || corrections?.labels.contains(where: { $0.id == reference.speakerID && $0.confirmedName != nil }) == true
                    guard explicit else { return segment }
                    return .init(id: segment.id, text: segment.text, originalRange: segment.originalRange,
                        language: segment.language, sourceID: segment.sourceID, isFinal: segment.isFinal,
                        isTimingUncertain: segment.isTimingUncertain, unverifiedSpeakerLabel: resolver.label(for: segment))
                }
                if preserved != segments {
                    transcript = .init(id: UUID(), sourceAudioRevisionID: transcript.sourceAudioRevisionID,
                        originalRange: transcript.originalRange, text: transcript.text, segments: preserved,
                        origin: .manual, parentRevisionID: transcript.id, createdAt: .now, provenance: transcript.provenance)
                    meeting.transcriptRevisions.append(transcript)
                }
            }
            meeting.diarizationRevisions = (meeting.diarizationRevisions ?? []) + [revision]
            jobs[index].state = .completed; meeting.diarizationJobs = jobs
            for noteIndex in meeting.notes.indices { meeting.notes[noteIndex].isStale = true }
        }
    }

    private func mutateDiarizationJob(_ meetingID: UUID, _ jobID: UUID,
                                      _ update: (inout DiarizationJob, Meeting) throws -> Void) throws {
        try mutateMeeting(meetingID) { meeting in
            var jobs = meeting.diarizationJobs ?? []
            guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { throw ProcessingError.jobNotFound }
            var job = jobs[index]; try update(&job, meeting); jobs[index] = job; meeting.diarizationJobs = jobs
        }
    }

    func enqueue(meetingID: UUID, job: ProcessingJob) throws {
        try mutateMeeting(meetingID) { meeting in
            guard job.state == .queued, !meeting.jobs.contains(where: { $0.id == job.id }),
                  !(meeting.diarizationJobs ?? []).contains(where: { $0.id == job.id }) else { throw ProcessingError.invalidTransition }
            guard meeting.audioRevisionID == job.inputRevisionID, meeting.audioSelection?.id == job.selectionRevisionID else { throw ProcessingError.staleInput }
            guard meeting.recordingSession?.state != .recording, meeting.recordingSession?.state != .paused,
                  meeting.pendingRecordingChunks?.isEmpty != false else { throw ProcessingError.invalidTransition }
            meeting.jobs.append(job)
        }
    }

    func start(meetingID: UUID, jobID: UUID) throws {
        try mutateJob(meetingID, jobID) { job, meeting in
            guard job.state == .queued else { throw ProcessingError.invalidTransition }
            guard job.inputRevisionID == meeting.audioRevisionID, job.selectionRevisionID == meeting.audioSelection?.id else { throw ProcessingError.staleInput }
            job.state = .running
        }
    }

    func checkpoint(meetingID: UUID, jobID: UUID, progress: Double, checkpoint: Double?) throws {
        try mutateJob(meetingID, jobID) { job, _ in
            guard job.state == .running else { throw ProcessingError.invalidTransition }
            guard progress.isFinite, (0...1).contains(progress), checkpoint.map({ $0.isFinite && $0 >= 0 }) ?? true else { throw ProcessingError.invalidProgress }
            guard progress >= (job.progress ?? 0), (checkpoint ?? 0) >= (job.checkpoint ?? 0) else { throw ProcessingError.invalidProgress }
            job.progress = progress
            job.checkpoint = checkpoint
        }
    }

    /// Persists staged final segments together with their compatibility fence.
    /// A stale worker cannot replace an accepted checkpoint or active transcript.
    func saveTranscriptionCheckpoint(meetingID: UUID, jobID: UUID, checkpoint: StoredTranscriptionCheckpoint) throws {
        try mutateJob(meetingID, jobID) { job, meeting in
            guard job.state == .running else { throw ProcessingError.invalidTransition }
            guard job.inputRevisionID == meeting.audioRevisionID, job.selectionRevisionID == meeting.audioSelection?.id,
                  checkpoint.audioRevisionID == meeting.audioRevisionID,
                  checkpoint.transcriptRevisionID == meeting.transcriptRevisions.last?.id,
                  checkpoint.activeRange == meeting.activeRange else { throw ProcessingError.staleInput }
            let sourceIDs = Set(meeting.audio.map(\.id))
            let positions = checkpoint.positions
            guard !checkpoint.engineID.isEmpty, !checkpoint.engineVersion.isEmpty,
                  Set(checkpoint.languageIdentifiers).count == checkpoint.languageIdentifiers.count,
                  Set(positions.map(\.sourceID)).count == positions.count,
                  positions.allSatisfy({ position in
                      guard sourceIDs.contains(position.sourceID), position.originalTime.isFinite,
                            let source = meeting.audio.first(where: { $0.id == position.sourceID }),
                            let first = source.chunks.map(\.originalRange.start).min(),
                            let last = source.chunks.map(\.originalRange.end).max() else { return false }
                      return position.originalTime >= max(first, checkpoint.activeRange?.start ?? first) &&
                          position.originalTime <= min(last, checkpoint.activeRange?.end ?? last)
                  }),
                  Set(checkpoint.finalizedSegments.map(\.id)).count == checkpoint.finalizedSegments.count,
                  checkpoint.finalizedSegments.allSatisfy({ segment in
                      guard segment.isFinal, segment.isTimingUncertain != true, let source = segment.sourceID,
                            let position = positions.first(where: { $0.sourceID == source }),
                            let range = segment.originalRange else { return false }
                      return range.start.isFinite && range.end.isFinite && range.start >= 0 &&
                          range.end >= range.start && range.end <= position.originalTime &&
                          (checkpoint.activeRange.map { range.start >= $0.start && range.end <= $0.end } ?? true)
                  }) else { throw ProcessingError.invalidProgress }
            if let old = job.resumeCheckpoint {
                guard old.audioRevisionID == checkpoint.audioRevisionID,
                      old.transcriptRevisionID == checkpoint.transcriptRevisionID,
                      old.activeRange == checkpoint.activeRange,
                      old.engineID == checkpoint.engineID, old.engineVersion == checkpoint.engineVersion,
                      old.languageIdentifiers == checkpoint.languageIdentifiers,
                      old.requireLanguageRestriction == checkpoint.requireLanguageRestriction,
                      old.positions.allSatisfy({ previous in
                          positions.contains { $0.sourceID == previous.sourceID && $0.originalTime >= previous.originalTime }
                      }),
                      checkpoint.finalizedSegments.starts(with: old.finalizedSegments) else { throw ProcessingError.invalidProgress }
            }
            job.resumeCheckpoint = checkpoint
        }
    }

    /// Transfer exactly the checked staged prefix to a new durable attempt.
    func resumeTranscription(meetingID: UUID, jobID: UUID, newJobID: UUID, expected: StoredTranscriptionCheckpoint) throws {
        try mutateMeeting(meetingID) { meeting in
            guard let old = meeting.jobs.first(where: { $0.id == jobID }) else { throw ProcessingError.jobNotFound }
            guard (old.state == .failed || old.state == .cancelled), old.resumeCheckpoint == expected,
                  !meeting.jobs.contains(where: { $0.id == newJobID }),
                  meeting.jobs.last(where: { $0.inputRevisionID == old.inputRevisionID })?.id == old.id,
                  meeting.recordingSession?.state != .recording, meeting.recordingSession?.state != .paused,
                  meeting.pendingRecordingChunks?.isEmpty != false else { throw ProcessingError.invalidTransition }
            guard old.inputRevisionID == meeting.audioRevisionID, old.selectionRevisionID == meeting.audioSelection?.id,
                  expected.audioRevisionID == meeting.audioRevisionID,
                  expected.transcriptRevisionID == meeting.transcriptRevisions.last?.id,
                  expected.activeRange == meeting.activeRange else { throw ProcessingError.staleInput }
            meeting.jobs.append(ProcessingJob(id: newJobID, state: .queued, inputRevisionID: old.inputRevisionID,
                                              resumeCheckpoint: expected, selectionRevisionID: old.selectionRevisionID))
        }
    }

    func cancel(meetingID: UUID, jobID: UUID) throws {
        try mutateJob(meetingID, jobID) { job, _ in
            guard job.state == .queued || job.state == .running else { throw ProcessingError.invalidTransition }
            job.state = .cancelled
        }
    }

    func fail(meetingID: UUID, jobID: UUID, failure: ProcessingFailure) throws {
        try mutateJob(meetingID, jobID) { job, _ in
            guard job.state == .running else { throw ProcessingError.invalidTransition }
            job.state = .failed
            job.failure = failure
        }
    }

    func retry(meetingID: UUID, jobID: UUID, newJobID: UUID) throws {
        try mutateMeeting(meetingID) { meeting in
            guard let old = meeting.jobs.first(where: { $0.id == jobID }) else { throw ProcessingError.jobNotFound }
            guard old.state == .failed || old.state == .cancelled, !meeting.jobs.contains(where: { $0.id == newJobID }),
                  !(meeting.diarizationJobs ?? []).contains(where: { $0.id == newJobID }) else { throw ProcessingError.invalidTransition }
            guard old.inputRevisionID == meeting.audioRevisionID, old.selectionRevisionID == meeting.audioSelection?.id else { throw ProcessingError.staleInput }
            guard meeting.recordingSession?.state != .recording, meeting.recordingSession?.state != .paused,
                  meeting.pendingRecordingChunks?.isEmpty != false else { throw ProcessingError.invalidTransition }
            guard meeting.jobs.last(where: { $0.inputRevisionID == old.inputRevisionID })?.id == old.id else { throw ProcessingError.invalidTransition }
            meeting.jobs.append(ProcessingJob(id: newJobID, state: .queued, inputRevisionID: old.inputRevisionID, checkpoint: old.checkpoint, selectionRevisionID: old.selectionRevisionID))
        }
    }

    func completeTranscript(meetingID: UUID, jobID: UUID, revision: TranscriptRevision) throws {
        try mutateMeeting(meetingID) { meeting in
            guard let index = meeting.jobs.firstIndex(where: { $0.id == jobID }) else { throw ProcessingError.jobNotFound }
            let job = meeting.jobs[index]
            guard job.state == .running else { throw ProcessingError.invalidTransition }
            guard job.inputRevisionID == meeting.audioRevisionID, job.selectionRevisionID == meeting.audioSelection?.id, revision.sourceAudioRevisionID == job.inputRevisionID,
                  revision.originalRange == meeting.activeRange else { throw ProcessingError.staleInput }
            // Newer jobs for the same input supersede older attempts, even if they finish first.
            guard !meeting.jobs[(index + 1)...].contains(where: { $0.inputRevisionID == job.inputRevisionID }) else { throw ProcessingError.staleInput }
            guard !meeting.transcriptRevisions.contains(where: { $0.id == revision.id }) else { throw ProcessingError.invalidTransition }
            meeting.transcriptRevisions.append(revision)
            if var jobs = meeting.noteGenerationJobs {
                for index in jobs.indices where jobs[index].state == .queued || jobs[index].state == .running { jobs[index].state = .cancelled }
                meeting.noteGenerationJobs = jobs
            }
            for noteIndex in meeting.notes.indices where meeting.notes[noteIndex].transcriptRevisionID != revision.id {
                meeting.notes[noteIndex].isStale = true
            }
            meeting.jobs[index].state = .completed
            meeting.jobs[index].progress = 1
        }
    }

    private func mutateJob(_ meetingID: UUID, _ jobID: UUID, _ update: (inout ProcessingJob, Meeting) throws -> Void) throws {
        try mutateMeeting(meetingID) { meeting in
            guard let index = meeting.jobs.firstIndex(where: { $0.id == jobID }) else { throw ProcessingError.jobNotFound }
            var job = meeting.jobs[index]
            try update(&job, meeting)
            meeting.jobs[index] = job
        }
    }

    // Global people are persisted with names and recognition work in one transaction.
    // They are independent of the older series-scoped enrollment store.
    func enablePostCallSpeakerDetection(meetingID: UUID) throws {
        try mutateMeeting(meetingID) { $0.postCallSpeakerDetection = true }
    }

    func savedPeopleLibrary() throws -> SavedPeopleLibrary { try read().savedPeople ?? .empty }

    func nameSpeaker(meetingID: UUID, request: SpeakerRenameRequest) throws -> MeetingSpeakerName {
        try nameSpeakers(meetingID: meetingID, request: request)[0]
    }

    func nameSpeakers(meetingID: UUID, request: SpeakerRenameRequest) throws -> [MeetingSpeakerName] {
        var snapshot = try read()
        guard let index = snapshot.meetings.firstIndex(where: { $0.id == meetingID && $0.deletionPending != true }) else { throw ProcessingError.meetingNotFound }
        var meeting = snapshot.meetings[index]
        guard meeting.audioRevisionID == request.audioRevisionID,
              meeting.transcriptRevisions.last?.id == request.transcriptRevisionID else { throw SpeakerIdentityError.staleInput }
        let resolver = TranscriptSpeakerIndex(meeting: meeting)
        for reference in request.references {
            let validSegment = meeting.transcriptRevisions.last?.segments?.contains(where: { resolver.reference(for: $0) == reference }) == true
            let validDiarization = meeting.diarizationRevisions?.last.map { diarization in
                diarization.sourceAudioRevisionID == meeting.audioRevisionID && diarization.id == reference.diarizationID
                    && diarization.turns.contains { $0.sourceID == reference.sourceID && $0.speakerID == reference.speakerID }
            } == true
            guard validSegment || validDiarization else { throw SpeakerIdentityError.staleInput }
        }
        let name = request.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 200 else { throw SpeakerIdentityError.invalidEnrollment }
        var library = snapshot.savedPeople ?? .empty
        let person: SavedPerson
        if let id = request.personID {
            guard let selected = library.people.first(where: { $0.id == id }), selected.name.localizedCaseInsensitiveCompare(name) == .orderedSame else { throw SpeakerIdentityError.staleInput }
            person = selected
        } else {
            let existing = library.people.filter { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
            guard request.createSeparatePerson || existing.count <= 1 else { throw SpeakerIdentityError.ambiguousPerson }
            if !request.createSeparatePerson, let match = existing.first { person = match }
            else { person = .init(id: UUID(), name: name); library.people.append(person) }
        }
        // Commit every member before voice learning starts; no partial grouped renames.
        let references = Set(request.references)
        // Remove a corrected attribution immediately, but retain an existing
        // sample for this person until a replacement is successfully learned.
        library.voices.removeAll { $0.meetingID == meetingID && references.contains($0.reference) && $0.personID != person.id }
        let bindings = request.references.map { reference in
            MeetingSpeakerName(id: UUID(), audioRevisionID: meeting.audioRevisionID, reference: reference,
                               personID: person.id, name: person.name, status: .learning)
        }
        meeting.speakerNames = (meeting.speakerNames ?? []).filter { !references.contains($0.reference) } + bindings
        meeting.speakerNamingRevisionID = UUID()
        meeting.speakerRecognition = nil
        Self.invalidateSpeakerNotes(&meeting)
        snapshot.meetings[index] = meeting
        if library != (snapshot.savedPeople ?? .empty) { Self.publishLibrary(&library, in: &snapshot) }
        else { snapshot.savedPeople = library }
        try write(snapshot)
        return bindings
    }

    func finishVoiceEnrollment(meetingID: UUID, bindingID: UUID, expectedLibraryVersion: UUID,
                               status: VoiceEnrollmentStatus, sample: SavedVoiceSample?, expectedKey: SpeakerRecognitionKey? = nil) throws {
        var snapshot = try read()
        guard let index = snapshot.meetings.firstIndex(where: { $0.id == meetingID && $0.deletionPending != true }),
              let bindingIndex = snapshot.meetings[index].speakerNames?.firstIndex(where: { $0.id == bindingID }),
              let binding = snapshot.meetings[index].speakerNames?[bindingIndex],
              binding.audioRevisionID == snapshot.meetings[index].audioRevisionID else { throw SpeakerIdentityError.staleInput }
        var library = snapshot.savedPeople ?? .empty
        guard library.version == expectedLibraryVersion else { throw SpeakerIdentityError.staleInput }
        if let sample {
            guard let expectedKey, SpeakerRecognitionKey.make(meeting: snapshot.meetings[index], library: library, space: sample.space) == expectedKey else { throw SpeakerIdentityError.staleInput }
            guard status == .saved, sample.personID == binding.personID, sample.reference == binding.reference,
                  sample.meetingID == meetingID, library.people.contains(where: { $0.id == sample.personID }) else { throw SpeakerIdentityError.invalidEnrollment }
            try SpeakerIdentityMatching.validate(sample.vector, space: sample.space)
            library.voices.removeAll { $0.meetingID == meetingID && $0.reference == binding.reference }
            // Retain a bounded set of explicitly taught examples for each person.
            while library.voices.filter({ $0.personID == sample.personID }).count >= 50 {
                if let oldest = library.voices.firstIndex(where: { $0.personID == sample.personID }) { library.voices.remove(at: oldest) }
            }
            library.voices.append(sample)
            Self.publishLibrary(&library, in: &snapshot)
        }
        snapshot.meetings[index].speakerNames?[bindingIndex].status = status
        try write(snapshot)
    }

    func updateSavedPerson(id: UUID, name: String) throws {
        var snapshot = try read()
        var library = snapshot.savedPeople ?? .empty
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 200, let index = library.people.firstIndex(where: { $0.id == id }) else { throw SpeakerIdentityError.invalidEnrollment }
        library.people[index].name = name
        for m in snapshot.meetings.indices {
            var changed = false
            for n in (snapshot.meetings[m].speakerNames ?? []).indices where snapshot.meetings[m].speakerNames?[n].personID == id {
                snapshot.meetings[m].speakerNames?[n].name = name; changed = true
            }
            if changed { snapshot.meetings[m].speakerNamingRevisionID = UUID(); Self.invalidateSpeakerNotes(&snapshot.meetings[m]) }
        }
        for m in snapshot.meetings.indices {
            if var display = snapshot.meetings[m].speakerRecognitionSnapshot {
                if display.assignments.contains(where: { $0.personID == id }) { Self.invalidateSpeakerNotes(&snapshot.meetings[m]) }
                for n in display.assignments.indices where display.assignments[n].personID == id {
                    display.assignments[n].name = name
                }
                if display.assignments.contains(where: { $0.personID == id }) {
                    display = .init(id: UUID(), key: display.key, state: .completed, assignments: display.assignments)
                }
                snapshot.meetings[m].speakerRecognitionSnapshot = display
            }
        }
        Self.publishLibrary(&library, in: &snapshot)
        try write(snapshot)
    }

    func forgetSavedVoice(personID: UUID) throws {
        var snapshot = try read()
        var library = snapshot.savedPeople ?? .empty
        library.voices.removeAll { $0.personID == personID }
        for m in snapshot.meetings.indices {
            if snapshot.meetings[m].speakerRecognitionSnapshot?.assignments.contains(where: { $0.personID == personID }) == true {
                if let display = snapshot.meetings[m].speakerRecognitionSnapshot {
                    snapshot.meetings[m].speakerRecognitionSnapshot = .init(id: UUID(), key: display.key, state: .completed,
                        assignments: display.assignments.filter { $0.personID != personID })
                }
                Self.invalidateSpeakerNotes(&snapshot.meetings[m])
            }
            for n in (snapshot.meetings[m].speakerNames ?? []).indices where snapshot.meetings[m].speakerNames?[n].personID == personID {
                snapshot.meetings[m].speakerNames?[n].status = .forgotten
            }
        }
        Self.publishLibrary(&library, in: &snapshot)
        try write(snapshot)
    }

    func beginSpeakerRecognition(meetingID: UUID, key: SpeakerRecognitionKey) throws -> UUID {
        var id = UUID()
        let library = try savedPeopleLibrary()
        try mutateMeeting(meetingID) { meeting in
            guard SpeakerRecognitionKey.make(meeting: meeting, library: library, space: key.space) == key else { throw SpeakerIdentityError.staleInput }
            if let work = meeting.speakerRecognition, work.key == key, work.state == .completed { id = work.id; return }
            meeting.speakerRecognition = .init(id: id, key: key, state: .running)
        }
        return id
    }

    func completeSpeakerRecognition(meetingID: UUID, workID: UUID, key: SpeakerRecognitionKey,
                                    assignments: [RecognizedPerson], failed: Bool = false) throws {
        let library = try savedPeopleLibrary()
        try mutateMeeting(meetingID) { meeting in
            guard meeting.speakerRecognition?.id == workID,
                  SpeakerRecognitionKey.make(meeting: meeting, library: library, space: key.space) == key else { throw SpeakerIdentityError.staleInput }
            guard assignments.allSatisfy({ match in library.people.contains { $0.id == match.personID && $0.name == match.name } }) else { throw SpeakerIdentityError.staleInput }
            meeting.speakerRecognition = .init(id: workID, key: key, state: failed ? .failed : .completed, assignments: assignments)
            if !failed { meeting.speakerRecognitionSnapshot = meeting.speakerRecognition }
            Self.invalidateSpeakerNotes(&meeting)
        }
    }

    nonisolated private static func publishLibrary(_ library: inout SavedPeopleLibrary, in snapshot: inout Snapshot) {
        library.version = UUID()
        snapshot.savedPeople = library
        for index in snapshot.meetings.indices {
            if snapshot.meetings[index].speakerRecognition?.assignments.isEmpty == false { invalidateSpeakerNotes(&snapshot.meetings[index]) }
            snapshot.meetings[index].speakerRecognition = nil
        }
    }
    nonisolated private static func invalidateSpeakerNotes(_ meeting: inout Meeting) {
        for index in meeting.notes.indices { meeting.notes[index].isStale = true }
        if var jobs = meeting.noteGenerationJobs {
            for index in jobs.indices where jobs[index].state == .running || jobs[index].state == .queued { jobs[index].state = .cancelled }
            meeting.noteGenerationJobs = jobs
        }
    }

    private func mutateMeeting(_ id: UUID, checkExistingAudioPaths: Bool = true,
                               _ update: (inout Meeting) throws -> Void) throws {
        var snapshot = try read()
        guard let index = snapshot.meetings.firstIndex(where: { $0.id == id }) else { throw ProcessingError.meetingNotFound }
        guard snapshot.meetings[index].deletionPending != true else { throw StorageError.deletionPending }
        let previous = snapshot.meetings[index]
        try update(&snapshot.meetings[index])
        let affected = Self.changedSpeakerReferences(before: previous, after: snapshot.meetings[index])
        if !affected.isEmpty {
            snapshot.meetings[index].speakerNames?.removeAll { affected.contains($0.reference) }
            snapshot.meetings[index].speakerNamingRevisionID = UUID()
            snapshot.meetings[index].speakerRecognition = nil
            var library = snapshot.savedPeople ?? .empty
            let count = library.voices.count
            library.voices.removeAll { $0.meetingID == id && affected.contains($0.reference) }
            if library.voices.count != count { Self.publishLibrary(&library, in: &snapshot) }
        }
        if let display = snapshot.meetings[index].speakerRecognitionSnapshot,
           !display.key.matchesDisplayInput(snapshot.meetings[index]) {
            snapshot.meetings[index].speakerRecognitionSnapshot = nil
        }
        try validate(snapshot.meetings[index], checkExistingAudioPaths: checkExistingAudioPaths)
        try validateDeletionConflicts(snapshot.meetings[index], snapshot: snapshot)
        try write(snapshot)
    }

    /// A later explicit speaker edit supersedes an older binding and its teaching sample.
    nonisolated private static func changedSpeakerReferences(before: Meeting, after: Meeting) -> Set<MeetingSpeakerReference> {
        var affected: Set<MeetingSpeakerReference> = []
        if let revision = after.transcriptRevisions.last, revision.id != before.transcriptRevisions.last?.id, revision.origin == .manual {
            let previous = Dictionary((before.transcriptRevisions.last?.segments ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let resolver = TranscriptSpeakerIndex(meeting: before)
            for segment in revision.segments ?? [] {
                if let old = previous[segment.id], old.unverifiedSpeakerLabel != segment.unverifiedSpeakerLabel,
                   segment.unverifiedSpeakerLabel != resolver.label(for: old) {
                    affected.insert(resolver.reference(for: old))
                }
            }
        }
        if let diarization = after.diarizationRevisions?.last,
           let next = after.speakerCorrections?.last(where: { $0.diarizationRevisionID == diarization.id }),
           next.id != before.speakerCorrections?.last(where: { $0.diarizationRevisionID == diarization.id })?.id {
            let old = before.speakerCorrections?.last(where: { $0.diarizationRevisionID == diarization.id })
                ?? SpeakerCorrectionPolicy.initial(diarization, transcriptID: before.transcriptRevisions.last?.id)
            var ids: Set<UUID> = []
            for label in old.labels + next.labels {
                if old.labels.first(where: { $0.id == label.id }) != next.labels.first(where: { $0.id == label.id }) { ids.insert(label.id) }
            }
            for assignment in next.assignments {
                if let prior = old.assignments.first(where: { $0.turnID == assignment.turnID }), prior.speakerID != assignment.speakerID {
                    if let id = prior.speakerID { ids.insert(id) }
                    if let id = assignment.speakerID { ids.insert(id) }
                }
            }
            for label in old.labels + next.labels where ids.contains(label.id) {
                affected.insert(.init(sourceID: label.sourceID, diarizationID: diarization.id, speakerID: label.id))
            }
        }
        return affected
    }

    private func audioPaths(_ meeting: Meeting) -> Set<String> {
        Set((meeting.audio.flatMap { $0.chunks.map(\.relativePath) } +
             (meeting.pendingRecordingChunks ?? []).map { $0.chunk.relativePath })
            .map { $0.precomposedStringWithCanonicalMapping.lowercased() })
    }

    private func resolvedAudioPaths(_ meeting: Meeting) throws -> Set<String> {
        var paths: Set<String> = []
        let references = meeting.audio.flatMap { $0.chunks.map(\.relativePath) } +
            (meeting.pendingRecordingChunks ?? []).map { $0.chunk.relativePath }
        for reference in references {
            do {
                if let url = try audioURL(for: reference) {
                    paths.insert(url.path.precomposedStringWithCanonicalMapping.lowercased())
                }
            } catch { throw MeetingDeletionError.sharedAudio }
        }
        return paths
    }

    private func validateDeletionOwnership(_ meeting: Meeting, snapshot: Snapshot) throws {
        let paths = audioPaths(meeting)
        let resolved = try resolvedAudioPaths(meeting)
        let audioRoot = root.appendingPathComponent("audio", isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        let ownFolder = audioRoot.appendingPathComponent(meeting.id.uuidString).path.precomposedStringWithCanonicalMapping.lowercased() + "/"
        let ownPrefix = meeting.id.uuidString.lowercased() + "/"
        for other in snapshot.meetings where other.id != meeting.id {
            let otherPaths = audioPaths(other)
            let otherResolved = try resolvedAudioPaths(other)
            let otherPrefix = other.id.uuidString.lowercased() + "/"
            let otherFolder = audioRoot.appendingPathComponent(other.id.uuidString).path.precomposedStringWithCanonicalMapping.lowercased() + "/"
            guard paths.isDisjoint(with: otherPaths), resolved.isDisjoint(with: otherResolved),
                  !otherPaths.contains(where: { $0.hasPrefix(ownPrefix) }),
                  !paths.contains(where: { $0.hasPrefix(otherPrefix) }),
                  !otherResolved.contains(where: { $0.hasPrefix(ownFolder) }),
                  !resolved.contains(where: { $0.hasPrefix(otherFolder) }) else { throw MeetingDeletionError.sharedAudio }
        }
    }

    /// Fences new references while an already-confirmed deletion is cleaning
    /// up, including legacy paths that are not under a meeting UUID directory.
    private func validateDeletionConflicts(_ meeting: Meeting, snapshot: Snapshot) throws {
        let paths = audioPaths(meeting)
        for deletedID in snapshot.deletedMeetingIDs ?? [] where deletedID != meeting.id {
            let prefix = deletedID.uuidString.lowercased() + "/"
            if paths.contains(where: { $0.hasPrefix(prefix) }) { throw MeetingDeletionError.sharedAudio }
        }
        for other in snapshot.meetings where other.id != meeting.id && other.deletionPending == true {
            try validateDeletionOwnership(other, snapshot: Snapshot(version: snapshot.version,
                meetings: [other, meeting], series: [], deletedMeetingIDs: snapshot.deletedMeetingIDs))
        }
    }

    /// Resolves only existing, app-owned files and rejects symlink escapes.
    func audioURL(for relativePath: String) throws -> URL? {
        let candidate = try checkedAudioURL(relativePath)
        guard FileManager.default.fileExists(atPath: candidate.path) else { return nil }
        let resolvedRoot = root.appendingPathComponent("audio", isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        let resolvedAppRoot = root.resolvingSymlinksInPath().standardizedFileURL
        guard resolvedRoot.path == resolvedAppRoot.appendingPathComponent("audio").path,
              resolved.path.hasPrefix(resolvedRoot.path + "/") else { throw StorageError.invalidAudioPath }
        return resolved
    }

    private func checkedAudioURL(_ path: String) throws -> URL {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, !path.hasPrefix("/"), !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw StorageError.invalidAudioPath
        }
        return root.appendingPathComponent("audio", isDirectory: true).appendingPathComponent(path)
    }

    private func validate(_ meeting: Meeting, checkExistingAudioPaths: Bool = true) throws {
        func validateRange(_ range: AudioRange) throws {
            guard range.start.isFinite, range.end.isFinite, range.start >= 0, range.end >= range.start else { throw StorageError.invalidAudioRange }
        }
        if let range = meeting.activeRange { try validateRange(range) }
        if let selection = meeting.audioSelection {
            guard selection.sourceAudioRevisionID == meeting.audioRevisionID, selection.range == meeting.activeRange else { throw AudioSelectionError.staleSelection }
        }
        for source in meeting.audio {
            for chunk in source.chunks {
                _ = try checkedAudioURL(chunk.relativePath)
                // A loaded snapshot may contain a newly replaced symlink. Its
                // metadata is inspectable; every file access still rejects it.
                if checkExistingAudioPaths { _ = try audioURL(for: chunk.relativePath) }
                try validateRange(chunk.originalRange)
            }
        }
        for gap in meeting.audioGaps ?? [] { try validateRange(gap.range) }
        let pendingChunks = meeting.pendingRecordingChunks ?? []
        guard Set(pendingChunks.map(\.sourceID)).count == pendingChunks.count,
              Set(pendingChunks.map { $0.chunk.id }).count == pendingChunks.count else { throw StorageError.invalidAudioRange }
        for pending in pendingChunks {
            let expectedPath = "\(meeting.id.uuidString)/\(pending.sourceID.uuidString)/\(pending.chunk.id.uuidString).caf"
            guard pending.chunk.relativePath == expectedPath,
                  meeting.audio.contains(where: { $0.id == pending.sourceID && $0.kind == pending.sourceKind }),
                  !meeting.audio.flatMap(\.chunks).contains(where: { $0.id == pending.chunk.id }) else { throw StorageError.invalidAudioPath }
            _ = try checkedAudioURL(pending.chunk.relativePath)
            try validateRange(pending.chunk.originalRange)
            for gap in pending.gaps {
                guard gap.sourceID == pending.sourceID else { throw StorageError.invalidAudioRange }
                try validateRange(gap.range)
            }
        }
        if let session = meeting.recordingSession {
            guard session.activeDuration.isFinite, session.activeDuration >= 0 else { throw RecordingSessionStoreError.invalidDuration }
        }
        for revision in meeting.transcriptRevisions {
            if let range = revision.originalRange { try validateRange(range) }
        }
    }

    private func read() throws -> Snapshot {
        guard FileManager.default.fileExists(atPath: metadataURL.path) else {
            return Snapshot(version: 2, meetings: [], series: [])
        }
        let data = try Data(contentsOf: metadataURL)
        let decoder = JSONDecoder()
        let version = try decoder.decode(Version.self, from: data).version
        var snapshot: Snapshot
        switch version {
        case 1:
            let old = try decoder.decode(LegacySnapshot.self, from: data)
            snapshot = Snapshot(version: 2, meetings: old.meetings.map {
                Meeting(id: $0.id, title: $0.title, createdAt: $0.createdAt)
            }, series: [])
        case 2:
            snapshot = try decoder.decode(Snapshot.self, from: data)
        default:
            throw StorageError.unsupportedVersion(version)
        }
        guard Set(snapshot.meetings.map(\.id)).count == snapshot.meetings.count else { throw StorageError.duplicateMeetingID }
        let cleanups = snapshot.pendingSpeakerProfileCleanups ?? []
        guard Set(cleanups.map(\.id)).count == cleanups.count else { throw StorageError.profileCleanupPending }
        if let library = snapshot.savedPeople {
            guard Set(library.people.map(\.id)).count == library.people.count,
                  Set(library.voices.map(\.id)).count == library.voices.count,
                  library.people.allSatisfy({ !$0.name.isEmpty && $0.name.count <= 200 }),
                  library.voices.allSatisfy({ voice in library.people.contains { $0.id == voice.personID } }) else { throw SpeakerIdentityError.storage }
            for voice in library.voices { try SpeakerIdentityMatching.validate(voice.vector, space: voice.space) }
        }
        for index in snapshot.meetings.indices {
            if snapshot.meetings[index].speakerRecognitionSnapshot == nil,
               let work = snapshot.meetings[index].speakerRecognition, work.state == .completed,
               let library = snapshot.savedPeople,
               var current = SpeakerRecognitionKey.make(meeting: snapshot.meetings[index], library: library, space: work.key.space) {
                // Policy upgrades request new inference but preserve a valid
                // legacy display until its replacement completes.
                current.matchingVersion = work.key.matchingVersion
                if current == work.key { snapshot.meetings[index].speakerRecognitionSnapshot = work }
            }
            if let display = snapshot.meetings[index].speakerRecognitionSnapshot,
               !display.key.matchesDisplayInput(snapshot.meetings[index]) {
                snapshot.meetings[index].speakerRecognitionSnapshot = nil
            }
            try validate(snapshot.meetings[index], checkExistingAudioPaths: false)
        }
        return snapshot
    }

    private func write(_ snapshot: Snapshot) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if snapshot.savedPeople != nil { try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try writeData(encoder.encode(snapshot), metadataURL)
        if snapshot.savedPeople != nil { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: metadataURL.path) }
        for observer in changeObservers.values { observer.yield(()) }
    }
}
