import Foundation

/// Learns only from explicit user actions. Background recognition never trains profiles.
@MainActor final class SavedVoiceService {
    typealias EngineProvider = @MainActor () async -> (any SpeakerFileEmbedding)?
    private let repository: LocalMeetingRepository
    private let registry: SpeakerIdentityWorkRegistry
    private let engineProvider: EngineProvider
    private let detectSpeakers: @MainActor (UUID) async -> Void
    private var observer: Task<Void, Never>?
    private var attempted: [UUID: SpeakerRecognitionKey] = [:]

    init(repository: LocalMeetingRepository, registry: SpeakerIdentityWorkRegistry,
         engine: @escaping EngineProvider, detectSpeakers: @escaping @MainActor (UUID) async -> Void = { _ in }) {
        self.repository = repository; self.registry = registry
        engineProvider = engine; self.detectSpeakers = detectSpeakers
    }

    func start() {
        guard observer == nil else { return }
        observer = Task { [weak self, repository] in
            let changes = await repository.changes()
            await self?.processPending()
            for await _ in changes {
                guard !Task.isCancelled else { break }
                await self?.processPending()
            }
        }
    }
    func stop() { observer?.cancel(); observer = nil }

    func rename(meetingID: UUID, request: SpeakerRenameRequest) async throws -> VoiceEnrollmentStatus {
        let bindings = try await repository.nameSpeakers(meetingID: meetingID, request: request)
        var statuses: [VoiceEnrollmentStatus] = []
        for binding in bindings { statuses.append(await enroll(meetingID: meetingID, binding: binding)) }
        return statuses.first(where: { $0 != .saved }) ?? .saved
    }

    private func enroll(meetingID: UUID, binding: MeetingSpeakerName) async -> VoiceEnrollmentStatus {
        guard let library = try? await repository.savedPeopleLibrary() else { return .failed }
        return await enroll(meetingID: meetingID, binding: binding, library: library)
    }

    private func enroll(meetingID: UUID, binding: MeetingSpeakerName, library: SavedPeopleLibrary) async -> VoiceEnrollmentStatus {
        var status: VoiceEnrollmentStatus = .failed
        var voice: SavedVoiceSample?
        var expectedKey: SpeakerRecognitionKey?
        if let engine = await engineProvider() {
            do {
                let token = try await registry.begin(meetingID: meetingID)
                do {
                    guard let meeting = try await repository.list().first(where: { $0.id == meetingID }),
                          meeting.speakerNames?.contains(where: { $0.id == binding.id }) == true,
                          let key = SpeakerRecognitionKey.make(meeting: meeting, library: library, space: engine.space),
                          let diarization = meeting.diarizationRevisions?.last else { throw SpeakerIdentityError.invalidEnrollment }
                    let correction = try Self.currentCorrection(meeting: meeting, diarization: diarization)
                    let sample = try SpeakerVoiceSamplePlanner.sample(meeting: meeting, diarization: diarization, corrections: correction, reference: binding.reference)
                    expectedKey = key
                    let vector = try await engine.embed(sample: sample)
                    voice = .init(id: UUID(), personID: binding.personID, meetingID: meetingID,
                                  reference: binding.reference, space: engine.space, vector: vector)
                    status = .saved
                    await registry.end(meetingID: meetingID, token: token)
                } catch {
                    await registry.end(meetingID: meetingID, token: token)
                    throw error
                }
            } catch SpeakerIdentityError.invalidEnrollment { status = .insufficientSpeech }
            catch SpeakerIdentityError.staleInput { status = .insufficientSpeech }
            catch { status = .failed }
        } else { status = .modelMissing }
        do {
            try await repository.finishVoiceEnrollment(meetingID: meetingID, bindingID: binding.id,
                expectedLibraryVersion: library.version, status: status, sample: voice, expectedKey: expectedKey)
        } catch {
            // The name was already committed. Never report enrollment failure as a failed rename.
            if let latest = try? await repository.savedPeopleLibrary() {
                try? await repository.finishVoiceEnrollment(meetingID: meetingID, bindingID: binding.id,
                    expectedLibraryVersion: latest.version, status: .failed, sample: nil)
            }
            return .failed
        }
        return status
    }

    private static func currentCorrection(meeting: Meeting, diarization: DiarizationRevision) throws -> SpeakerCorrectionRevision {
        if let saved = meeting.speakerCorrections?.last(where: { $0.diarizationRevisionID == diarization.id }) {
            guard saved.transcriptRevisionID == meeting.transcriptRevisions.last?.id,
                  saved.audioSelectionRevisionID == meeting.audioSelection?.id else { throw SpeakerIdentityError.staleInput }
            return saved
        }
        return SpeakerCorrectionPolicy.initial(diarization, transcriptID: meeting.transcriptRevisions.last?.id)
    }

    /// Called on startup and repository changes. Completed/failed keys do not loop.
    func processPending() async {
        guard !Task.isCancelled, let meetings = try? await repository.list() else { return }
        for meeting in meetings where meeting.recordingSession?.state != .recording && meeting.recordingSession?.state != .paused {
            guard !Task.isCancelled else { return }
            if meeting.postCallSpeakerDetection == true, meeting.recordingSession?.state == .finished,
               meeting.diarizationRevisions?.last.map({ $0.sourceAudioRevisionID == meeting.audioRevisionID && $0.originalRange == meeting.activeRange }) != true,
               !(meeting.diarizationJobs ?? []).contains(where: { $0.inputRevisionID == meeting.audioRevisionID && $0.selectionRevisionID == meeting.audioSelection?.id }) {
                await detectSpeakers(meeting.id)
            }
        }
        guard let engine = await engineProvider() else { return }
        // Earlier app versions saved Rename as transcript edits alone. Recover
        // that explicit teaching once; never promote inferred or imported names.
        for meeting in (try? await repository.list()) ?? [] {
            guard !Task.isCancelled else { return }
            guard meeting.recordingSession?.state != .recording, meeting.recordingSession?.state != .paused,
                  let diarization = meeting.diarizationRevisions?.last,
                  diarization.sourceAudioRevisionID == meeting.audioRevisionID,
                  diarization.originalRange == meeting.activeRange,
                  let revision = meeting.transcriptRevisions.last else { continue }
            let resolver = TranscriptSpeakerIndex(meeting: meeting)
            for row in resolver.speakerRows(in: revision.segments ?? []) {
                guard row.reference.providerLabel != nil,
                      row.segments.contains(where: { resolver.isManuallyNamed($0) }),
                      !(meeting.speakerNames ?? []).contains(where: { $0.audioRevisionID == meeting.audioRevisionID && $0.reference == row.reference }) else { continue }
                _ = try? await rename(meetingID: meeting.id, request: .init(reference: row.reference,
                    audioRevisionID: meeting.audioRevisionID, transcriptRevisionID: revision.id, name: row.label))
            }
        }
        guard let library = try? await repository.savedPeopleLibrary(),
              !library.voices.isEmpty else { return }
        for meeting in (try? await repository.list()) ?? [] {
            guard !Task.isCancelled else { return }
            guard meeting.recordingSession?.state != .recording, meeting.recordingSession?.state != .paused,
                  let key = SpeakerRecognitionKey.make(meeting: meeting, library: library, space: engine.space),
                  attempted[meeting.id] != key else { continue }
            if let work = meeting.speakerRecognition, work.key == key, work.state == .completed { continue }
            await recognize(meeting: meeting, key: key, library: library, engine: engine)
        }
    }

    private func recognize(meeting: Meeting, key: SpeakerRecognitionKey, library: SavedPeopleLibrary, engine: any SpeakerFileEmbedding) async {
        guard let token = try? await registry.begin(meetingID: meeting.id) else { return }
        attempted[meeting.id] = key
        var workID: UUID?
        do {
            let id = try await repository.beginSpeakerRecognition(meetingID: meeting.id, key: key)
            workID = id
            guard let diarization = meeting.diarizationRevisions?.last else { throw SpeakerIdentityError.staleInput }
            let correction = try Self.currentCorrection(meeting: meeting, diarization: diarization)
            var assignments: [RecognizedPerson] = []
            for label in correction.labels {
                try Task.checkCancellation()
                let reference = MeetingSpeakerReference(sourceID: label.sourceID, diarizationID: diarization.id, speakerID: label.id)
                guard label.confirmedName == nil,
                      !(meeting.speakerNames ?? []).contains(where: { $0.audioRevisionID == meeting.audioRevisionID && $0.reference == reference }) else { continue }
                guard let sample = try? SpeakerVoiceSamplePlanner.sample(meeting: meeting, diarization: diarization, corrections: correction, speakerID: label.id) else { continue }
                let vector = try await engine.embed(sample: sample)
                if let person = try SavedVoiceMatching.match(vector: vector, space: engine.space, library: library) {
                    assignments.append(.init(reference: reference, personID: person.id, name: person.name))
                }
            }
            try await repository.completeSpeakerRecognition(meetingID: meeting.id, workID: id, key: key, assignments: assignments)
        } catch {
            if let id = workID, !Task.isCancelled {
                try? await repository.completeSpeakerRecognition(meetingID: meeting.id, workID: id, key: key, assignments: [], failed: true)
            }
        }
        await registry.end(meetingID: meeting.id, token: token)
    }
}
