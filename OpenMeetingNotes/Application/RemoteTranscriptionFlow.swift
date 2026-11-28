import Foundation

nonisolated struct PreparedRemoteTranscription: Equatable, Sendable {
    let meetingID: UUID
    let selectionRevisionID: UUID?
    let configuration: ProviderConfiguration
    let request: FileTranscriptionRequest
    let languageCodes: [String]
}
@MainActor struct PrepareRemoteTranscription {
    let repository: any MeetingRepository
    let providers: any ProviderConfigurationStore
    let languageDefaults: any LanguagePreferencesStore
    let validateProvider: @Sendable (ProviderConfiguration) throws -> Void
    let mapLanguages: @Sendable (Set<String>) throws -> [String]
    func callAsFunction(meetingID: UUID, providerID: UUID) async throws -> PreparedRemoteTranscription {
        guard let meeting = try await repository.list().first(where: { $0.id == meetingID }), let audio = meeting.audioRevisionID,
              let config = try await providers.list().first(where: { $0.id == providerID }),
              meeting.recordingSession?.state != .recording, meeting.recordingSession?.state != .paused,
              meeting.pendingRecordingChunks?.isEmpty != false else { throw TranscriptionError.unavailable }
        try validateProvider(config)
        // Recovery metadata can describe missing committed or pending chunks.
        // Reject before disclosure or upload rather than silently transcribing
        // an incomplete selection as if it represented the full scope.
        guard ProcessingAudioAvailability.isComplete(meeting) else { throw TranscriptionError.invalidInput }
        let chunks = meeting.audio.flatMap { source in source.chunks.map { TranscriptionAudioChunk(relativePath: $0.relativePath, sourceID: source.id, originalRange: $0.originalRange) } }
        guard !chunks.isEmpty else { throw TranscriptionError.invalidInput }
        let languages = try meeting.preferredLanguages.map { try LanguagePreferences($0) } ?? languageDefaults.load()
        let codes = try mapLanguages(Set(languages.identifiers))
        return .init(meetingID: meetingID, selectionRevisionID: meeting.audioSelection?.id, configuration: config,
                     request: .init(inputRevisionID: audio, chunks: chunks, activeRange: meeting.activeRange,
                                    options: .init(languageHints: Set(languages.identifiers), requireLanguageRestriction: false)), languageCodes: codes)
    }
}
@MainActor struct StartPreparedRemoteTranscription {
    let repository: any MeetingRepository & ProcessingStore
    let providers: any ProviderConfigurationStore
    let secrets: any ProviderSecretStore
    let languageDefaults: any LanguagePreferencesStore
    let runner: TranscriptJobRunner
    let validateProvider: @Sendable (ProviderConfiguration) throws -> Void
    let mapLanguages: @Sendable (Set<String>) throws -> [String]
    let makeEngine: @MainActor (ProviderConfiguration, String) throws -> any FileTranscribing
    func callAsFunction(_ prepared: PreparedRemoteTranscription) async throws -> UUID {
        let prepare = PrepareRemoteTranscription(repository: repository, providers: providers, languageDefaults: languageDefaults,
                                                 validateProvider: validateProvider, mapLanguages: mapLanguages)
        guard try await prepare(meetingID: prepared.meetingID, providerID: prepared.configuration.id) == prepared else { throw ProcessingError.staleInput }
        guard let secret = try await secrets.get(id: prepared.configuration.credentialID), !secret.isEmpty else { throw TranscriptionError.permissionRequired }
        let engine = try makeEngine(prepared.configuration, secret)
        let id = UUID()
        try await repository.enqueue(meetingID: prepared.meetingID, job: .init(id: id, state: .queued, inputRevisionID: prepared.request.inputRevisionID, selectionRevisionID: prepared.selectionRevisionID))
        let reporter = TranscriptionProgressReporter(store: repository, meetingID: prepared.meetingID, jobID: id)
        do {
            try await runner.start(meetingID: prepared.meetingID, jobID: id) {
                guard try await prepare(meetingID: prepared.meetingID, providerID: prepared.configuration.id) == prepared else { throw ProcessingError.staleInput }
                let result = try await engine.transcribe(prepared.request) { value in await reporter.report(value) }
                guard result.inputRevisionID == prepared.request.inputRevisionID else { throw TranscriptionError.invalidOutput }
                return TranscriptRevision(id: UUID(), sourceAudioRevisionID: prepared.request.inputRevisionID,
                    originalRange: prepared.request.activeRange, text: result.segments.map(\.text).joined(separator: " "), segments: result.segments,
                    provenance: .init(provider: "OpenAI", model: prepared.configuration.model, destination: prepared.configuration.baseURL))
            }
        } catch { try? await repository.cancel(meetingID: prepared.meetingID, jobID: id); throw error }
        return id
    }
}
