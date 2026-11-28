import Foundation
actor FlowSecrets: ProviderSecretStore {
    var values: [UUID: String] = [:]
    func put(id: UUID, secret: String) { values[id] = secret }
    func get(id: UUID) -> String? { values[id] }
    func remove(id: UUID) { values.removeValue(forKey: id) }
}
actor FlowHTTP: ProviderHTTPClient {
    var requests: [URLRequest] = []
    let response: Data
    init(response: Data) { self.response = response }
    func send(_ request: URLRequest, maxResponseBytes: Int) async throws -> ProviderHTTPResponse { requests.append(request); return .init(status: 200, data: response) }
    func count() -> Int { requests.count }
    func lastRequest() -> URLRequest? { requests.last }
}
@main struct NoteGenerationFlowCheck {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-note-flow-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let meetings = LocalMeetingRepository(root: root), secrets = FlowSecrets(), providers = LocalProviderConfigurationStore(root: root, secrets: secrets)
        let config = ProviderConfiguration(id: UUID(), name: "Mock", kind: .openAICompatible, baseURL: URL(string: "https://example.test/v1")!, model: "fixture", credentialID: UUID())
        let alternative = ProviderConfiguration(id: UUID(), name: "Alternative", kind: .openAICompatible, baseURL: URL(string: "https://alternative.example.test/v1")!, model: "alternate-fixture", credentialID: UUID())
        try await providers.save(config, newSecret: "fake-key")
        try await providers.save(alternative, newSecret: "alternate-key")
        let audio = UUID(), meetingID = UUID(), segmentID = UUID(), transcriptID = UUID()
        let sourceID = UUID(), speakerID = UUID()
        let diarization = DiarizationRevision(id: UUID(), sourceAudioRevisionID: audio, originalRange: nil,
            provenance: .init(modelID: "fixture", modelVersion: "1", runtimeVersion: "1"),
            turns: [.init(id: UUID(), sourceID: sourceID, speakerID: speakerID, originalRange: .init(start: 0, end: 1))])
        let segment = TimedTranscriptSegment(id: segmentID, text: "Alex approved the plan. Сьогодні перевірю звіт.", originalRange: .init(start: 0, end: 1), language: nil)
        let transcript = TranscriptRevision(id: transcriptID, sourceAudioRevisionID: audio, originalRange: nil, text: segment.text, segments: [segment])
        try await meetings.save(.init(id: meetingID, title: "fixture", createdAt: .now, audioRevisionID: audio, transcriptRevisions: [transcript], diarizationRevisions: [diarization]))
        let summary = NoteDraftItem(text: "The plan was approved.", evidence: [.init(segmentID: segmentID, quote: "Alex approved the plan.")])
        let actionEvidence = [NoteEvidenceReference(segmentID: segmentID, quote: "Сьогодні перевірю звіт.")]
        let providerDraft = NoteDraft(summary: [summary], decisions: [], actions: [
            .init(text: "Review the report", owner: nil, dueDate: "сегодня", evidence: actionEvidence),
            .init(text: "Check the figures", owner: "Alex", dueDate: "Сьогодні", evidence: actionEvidence)
        ])
        let draft = NoteDraft(summary: [summary], decisions: [], actions: [
            .init(text: "Review the report", owner: nil, dueDate: nil, evidence: actionEvidence),
            .init(text: "Check the figures", owner: nil, dueDate: "Сьогодні", evidence: actionEvidence)
        ])
        let text = String(data: try JSONEncoder().encode(providerDraft), encoding: .utf8)!
        let body = try JSONSerialization.data(withJSONObject: ["usage": ["cost": 0.012345], "choices": [["finish_reason": "stop", "message": ["role": "assistant", "content": text]]]])
        let client = FlowHTTP(response: body), runner = NoteGenerationRunner(store: meetings)
        let template = NotePromptTemplate.builtIns[2]
        let prepare = PrepareNoteGeneration(meetings: meetings, providers: providers)
        let withoutDefault = try await prepare(meetingID: meetingID)
        precondition(withoutDefault.defaultProviderID == nil && withoutDefault.providers.count == 2)
        try await providers.select(id: config.id)
        let options = try await prepare(meetingID: meetingID)
        precondition(options.defaultProviderID == config.id)
        let chosenProvider = options.providers.first { $0.id == alternative.id }!
        let prepared = options.selecting(chosenProvider, template: template)
        let before = await client.count(); precondition(before == 0)
        let id = try await StartPreparedNoteGeneration(meetings: meetings, providers: providers, secrets: secrets, runner: runner, makeAdapter: { config, secret in OpenAICompatibleNoteAdapter(configuration: config, secret: secret, client: client) })(prepared)
        guard await runner.waitUntilStopped([id]) else { fatalError("job did not finish") }
        let calls = await client.count(), saved = try await LocalMeetingRepository(root: root).list().first!
        var pricedDraft = draft
        pricedDraft.reportedCostUSD = 0.012345
        precondition(calls == 1 && saved.generatedNoteRevisions?.last?.draft == pricedDraft && saved.noteGenerationJobs?.last?.state == .completed)
        precondition(saved.generatedNoteRevisions?.last?.template == template && saved.noteGenerationJobs?.last?.template == template)
        let sent = await client.lastRequest()
        precondition(sent?.url?.absoluteString == "https://alternative.example.test/v1/chat/completions")
        precondition(sent?.value(forHTTPHeaderField: "Authorization") == "Bearer alternate-key")
        precondition(saved.noteGenerationJobs?.last?.providerID == alternative.id && saved.noteGenerationJobs?.last?.model == alternative.model)
        let retainedDefault = try await providers.selectedID()
        precondition(retainedDefault == config.id)
        let originalNote = saved.generatedNoteRevisions!.last!
        _ = try await meetings.editGeneratedNote(meetingID: meetingID, expectedRevisionID: originalNote.id, edit: .replaceDraft(draft))
        let editedNote = try await meetings.list().first!.generatedNoteRevisions!.last!
        precondition(editedNote.template == template)
        let reopened = try await LocalMeetingRepository(root: root).list().first!
        precondition(reopened.generatedNoteRevisions?.last?.draft.reportedCostUSD == 0.012345)
        let priced = ProviderConfiguration(id: UUID(), name: "OpenAI", kind: .openAICompatible,
            baseURL: ProviderKind.openAICompatible.defaultBaseURL, model: "gpt-6-luna", credentialID: UUID())
        try await providers.save(priced, newSecret: nil)
        let pricedOptions = try await prepare(meetingID: meetingID)
        let pricedProvider = pricedOptions.providers.first { $0.id == priced.id }!
        let withEstimate = pricedOptions.selecting(pricedProvider, template: template)
        guard let estimate = withEstimate.costEstimate else { fatalError("GPT-6 Luna estimate missing") }
        precondition(estimate.lowUSD > 0 && abs(estimate.highUSD - estimate.lowUSD - 0.00075) < 0.00000001)
        var customEndpoint = pricedProvider
        customEndpoint.baseURL = alternative.baseURL
        precondition(pricedOptions.selecting(customEndpoint, template: template).costEstimate == nil)
        let badResponse = FlowHTTP(response: Data("invalid response".utf8))
        let failedID = try await StartPreparedNoteGeneration(meetings: meetings, providers: providers, secrets: secrets, runner: runner, makeAdapter: { config, secret in
            OpenAICompatibleNoteAdapter(configuration: config, secret: secret, client: badResponse)
        })(withEstimate)
        guard await runner.waitUntilStopped([failedID]) else { fatalError("failed job did not finish") }
        let afterFailure = try await meetings.list().first!
        precondition(afterFailure.noteGenerationJobs?.last?.state == .failed)
        precondition(afterFailure.noteGenerationJobs?.last?.costEstimate == estimate)
        precondition(afterFailure.generatedNoteRevisions == [editedNote])
        let staleSpeaker = try await prepare(meetingID: meetingID).selecting(chosenProvider)
        _ = try await meetings.correctSpeakers(meetingID: meetingID, diarizationRevisionID: diarization.id, expectedRevisionID: nil, correction: .name(speakerID: speakerID, name: "Alex"))
        do { _ = try await StartPreparedNoteGeneration(meetings: meetings, providers: providers, secrets: secrets, runner: runner, makeAdapter: { config, secret in OpenAICompatibleNoteAdapter(configuration: config, secret: secret, client: client) })(staleSpeaker); fatalError("stale speaker disclosure sent") } catch ProcessingError.staleInput {}
        let afterSpeaker = await client.count(); precondition(afterSpeaker == 1)
        let stale = try await prepare(meetingID: meetingID).selecting(chosenProvider)
        _ = try await meetings.editTranscript(meetingID: meetingID, expectedRevisionID: transcriptID, edit: .segments([.init(segmentID: segmentID, text: "Changed")]))
        do { _ = try await StartPreparedNoteGeneration(meetings: meetings, providers: providers, secrets: secrets, runner: runner, makeAdapter: { config, secret in OpenAICompatibleNoteAdapter(configuration: config, secret: secret, client: client) })(stale); fatalError("stale disclosed payload sent") } catch ProcessingError.staleInput {}
        let after = await client.count(); precondition(after == 1)

        let trimmedRange = AudioRange(start: 1, end: 2)
        let trimmedID = UUID()
        try await meetings.save(.init(id: trimmedID, title: "Trimmed fixture", createdAt: .now,
            audioRevisionID: audio, activeRange: trimmedRange, transcriptRevisions: [transcript]))
        let beforeRetranscription = try await prepare(meetingID: trimmedID)
        precondition(beforeRetranscription.request.transcriptRevisionID == transcript.id)
        precondition(beforeRetranscription.request.transcriptText == transcript.text)
        let currentTranscriptID = try await meetings.importTranscript(meetingID: trimmedID, expectedAudioID: audio,
            expectedSelectionID: nil, expectedTranscriptID: transcript.id,
            imported: .init(text: "Current selection", segments: nil))
        let current = try await prepare(meetingID: trimmedID)
        precondition(current.defaultProviderID == config.id && current.request.transcriptRevisionID == currentTranscriptID)
        let noProviders = PrepareNoteGeneration(meetings: meetings, providers: LocalProviderConfigurationStore(
            root: root.appendingPathComponent("no-providers"), secrets: secrets))
        do {
            _ = try await noProviders(meetingID: trimmedID)
            fatalError("missing provider configuration was accepted")
        } catch NoteGenerationError.noUsableProvider {}
        print("Explicit note generation flow checks passed")
    }
}
