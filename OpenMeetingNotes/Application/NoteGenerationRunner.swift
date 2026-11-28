import Foundation

actor NoteGenerationRunner {
    private let store: any NoteGenerationStore
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var starting: Set<UUID> = []
    private var cancelling: Set<UUID> = []
    init(store: any NoteGenerationStore) { self.store = store }
    func start(meetingID: UUID, jobID: UUID, operation: @escaping @Sendable () async throws -> NoteDraft) async throws {
        guard tasks[jobID] == nil, !cancelling.contains(jobID), starting.insert(jobID).inserted else { throw ProcessingError.invalidTransition }
        defer { starting.remove(jobID); cancelling.remove(jobID) }
        try await store.startNote(meetingID: meetingID, jobID: jobID)
        guard !cancelling.contains(jobID) else { return }
        tasks[jobID] = Task {
            do { let draft = try await operation(); try Task.checkCancellation(); try await store.completeNote(meetingID: meetingID, jobID: jobID, draft: draft) }
            catch { if !Task.isCancelled { try? await store.failNote(meetingID: meetingID, jobID: jobID) } }
            self.finished(jobID)
        }
    }
    func cancel(meetingID: UUID, jobID: UUID) async throws {
        guard cancelling.insert(jobID).inserted else { throw ProcessingError.invalidTransition }
        defer { if !starting.contains(jobID) { cancelling.remove(jobID) } }
        try await store.cancelNote(meetingID: meetingID, jobID: jobID); tasks[jobID]?.cancel()
    }
    func cancelAfterDeletion(_ ids: [UUID]) {
        for id in ids { if starting.contains(id) { cancelling.insert(id) }; tasks[id]?.cancel() }
    }
    func waitUntilStopped(_ ids: [UUID], timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ids.contains(where: { tasks[$0] != nil || starting.contains($0) }) {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }
    private func finished(_ id: UUID) { tasks.removeValue(forKey: id) }
}

nonisolated struct PreparedNoteGeneration: Sendable {
    let meetingID: UUID
    let speakerStateID: UUID?
    let configuration: ProviderConfiguration
    let request: NoteGenerationRequest

    var costEstimate: NoteCostEstimate? {
        ProviderNotePayload.costEstimate(request, configuration: configuration)
    }
}

nonisolated struct NoteGenerationOptions: Identifiable, Sendable {
    var id: UUID { meetingID }
    let meetingID: UUID
    let speakerStateID: UUID?
    let providers: [ProviderConfiguration]
    let defaultProviderID: UUID?
    let request: NoteGenerationRequest

    func selecting(_ provider: ProviderConfiguration, template: NotePromptTemplate? = nil) -> PreparedNoteGeneration {
        var input = request
        input.template = template
        return .init(meetingID: meetingID, speakerStateID: speakerStateID,
                     configuration: provider, request: input)
    }
}
@MainActor struct PrepareNoteGeneration {
    let meetings: any MeetingRepository
    let providers: any ProviderConfigurationStore
    func callAsFunction(meetingID: UUID) async throws -> NoteGenerationOptions {
        guard let meeting = try await meetings.list().first(where: { $0.id == meetingID }) else { throw NoteGenerationError.unavailable }
        let request = try NoteValidation.request(meeting: meeting)
        let defaultProviderID = try await providers.selectedID()
        let configurations = try await providers.list().filter { (try? ProviderEndpoint.validate($0)) != nil }
        guard !configurations.isEmpty else { throw NoteGenerationError.noUsableProvider }
        guard try JSONEncoder().encode(request).count <= 512_000 else { throw NoteGenerationError.contextTooLarge }
        return .init(meetingID: meetingID,
                     speakerStateID: NoteValidation.speakerStateID(meeting: meeting), providers: configurations,
                     defaultProviderID: configurations.first { $0.id == defaultProviderID }?.id, request: request)
    }
}
@MainActor struct StartPreparedNoteGeneration {
    let meetings: any MeetingRepository & NoteGenerationStore
    let providers: any ProviderConfigurationStore
    let secrets: any ProviderSecretStore
    let runner: NoteGenerationRunner
    let makeAdapter: @MainActor (ProviderConfiguration, String?) throws -> any NoteGenerating
    func callAsFunction(_ prepared: PreparedNoteGeneration) async throws -> UUID {
        guard let meeting = try await meetings.list().first(where: { $0.id == prepared.meetingID }),
              NoteValidation.speakerStateID(meeting: meeting) == prepared.speakerStateID,
              try NoteValidation.request(meeting: meeting) == prepared.request.transcriptInput,
              try await providers.list().contains(prepared.configuration) else { throw ProcessingError.staleInput }
        guard prepared.request.template?.isValid != false else { throw NoteGenerationError.invalidInput }
        guard try JSONEncoder().encode(prepared.request).count <= 512_000 else { throw NoteGenerationError.contextTooLarge }
        let secret = try await secrets.get(id: prepared.configuration.credentialID)
        let adapter = try makeAdapter(prepared.configuration, secret)
        let id = UUID()
        var job = NoteGenerationJob(id: id, transcriptRevisionID: prepared.request.transcriptRevisionID,
            providerID: prepared.configuration.id, providerName: prepared.configuration.name,
            model: prepared.configuration.model, destination: prepared.configuration.baseURL, state: .queued)
        job.speakerStateID = prepared.speakerStateID
        job.template = prepared.request.template
        job.costEstimate = prepared.costEstimate
        try await meetings.enqueueNote(meetingID: prepared.meetingID, job: job)
        do {
            try await runner.start(meetingID: prepared.meetingID, jobID: id) {
                guard try await providers.list().contains(prepared.configuration) else { throw NoteGenerationError.unavailable }
                return try await adapter.generate(prepared.request)
            }
        }
        catch { try? await meetings.cancelNote(meetingID: prepared.meetingID, jobID: id); throw error }
        return id
    }
}
