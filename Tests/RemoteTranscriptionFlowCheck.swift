import Foundation
actor RemoteFlowSecrets: ProviderSecretStore {
    var values: [UUID: String] = [:]
    func put(id: UUID, secret: String) { values[id] = secret }
    func get(id: UUID) -> String? { values[id] }
    func remove(id: UUID) { values.removeValue(forKey: id) }
}
actor RemoteFlowClient: ProviderHTTPClient {
    var count = 0
    func send(_ request: URLRequest, maxResponseBytes: Int) async throws -> ProviderHTTPResponse { count += 1; return .init(status: 200, data: Data("{\"text\":\"synthetic\"}".utf8)) }
    func calls() -> Int { count }
}
struct RemoteDiagnostics: ProcessingDiagnostics { func record(_ event: ProcessingDiagnosticEvent) async {} }
@MainActor final class RemoteLanguages: LanguagePreferencesStore {
    func load() throws -> LanguagePreferences { try LanguagePreferences([]) }
    func save(_ value: LanguagePreferences) throws {}
}
@main struct RemoteTranscriptionFlowCheck {
    @MainActor static func main() async throws {
        guard CommandLine.arguments.count == 2 else { fatalError("tone CAF") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-remote-flow-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("audio/fixture"); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[1]), to: folder.appendingPathComponent("tone.caf"))
        let repository = LocalMeetingRepository(root: root), secrets = RemoteFlowSecrets(), providers = LocalProviderConfigurationStore(root: root, secrets: secrets)
        let config = ProviderConfiguration(id: UUID(), name: "OpenAI fixture", kind: .openAICompatible, baseURL: URL(string: "https://api.openai.com/v1")!, model: "gpt-transcribe", credentialID: UUID())
        try await providers.save(config, newSecret: "fake")
        let meetingID = UUID(), audio = UUID(), source = UUID()
        var meeting = Meeting(id: meetingID, title: "fixture", createdAt: .now,
            audio: [.init(id: source, kind: "microphone", chunks: [.init(id: UUID(), relativePath: "fixture/tone.caf", originalRange: .init(start: 0, end: 2))])], audioRevisionID: audio)
        meeting.preferredLanguages = ["en", "ru"]
        try await repository.save(meeting)
        let languages = RemoteLanguages(), client = RemoteFlowClient(), runner = TranscriptJobRunner(store: repository, diagnostics: RemoteDiagnostics())
        let prepare = PrepareRemoteTranscription(repository: repository, providers: providers, languageDefaults: languages, validateProvider: { _ = try OpenAITranscriptionContract.endpoint($0) }, mapLanguages: { try OpenAITranscriptionContract.languageCodes($0) })
        let starter = StartPreparedRemoteTranscription(repository: repository, providers: providers, secrets: secrets, languageDefaults: languages, runner: runner, validateProvider: { _ = try OpenAITranscriptionContract.endpoint($0) }, mapLanguages: { try OpenAITranscriptionContract.languageCodes($0) }, makeEngine: { config, secret in OpenAIFileTranscriber(configuration: config, secret: secret, repository: repository, client: client) })
        let disclosed = try await prepare(meetingID: meetingID, providerID: config.id)
        precondition(disclosed.request.options.languageHints == ["en", "ru"] && disclosed.languageCodes == ["en", "ru"])
        let before = await client.calls(); precondition(before == 0)
        let job = try await starter(disclosed)
        guard await runner.waitUntilStopped([job]) else { fatalError("remote job did not finish") }
        let saved = try await repository.list().first!, count = await client.calls()
        precondition(count == 1 && saved.transcriptRevisions.last?.text == "synthetic" && saved.transcriptRevisions.last?.segments?.first?.isTimingUncertain == true && saved.transcriptRevisions.last?.provenance?.model == "gpt-transcribe")
        let stale = try await prepare(meetingID: meetingID, providerID: config.id)
        _ = try await repository.setAudioSelection(meetingID: meetingID, expectedSelectionID: nil, expectedAudioID: audio, range: .init(start: 0.5, end: 1.5))
        do { _ = try await starter(stale); fatalError("stale audio scope uploaded") } catch ProcessingError.staleInput {}
        let after = await client.calls(); precondition(after == 1)
        let chunkID = UUID(), missingID = UUID()
        let recovered = Meeting(id: UUID(), title: "recovery fixture", createdAt: .now,
            audio: [.init(id: source, kind: "microphone", chunks: [.init(id: chunkID, relativePath: "fixture/tone.caf", originalRange: .init(start: 0, end: 2))])],
            audioRevisionID: UUID(), recordingRecovery: .init(readableChunkIDs: [chunkID],
                unavailable: [.init(sourceID: source, chunkID: missingID, range: .init(start: 2, end: 3), reason: .missing)], durableEnd: 2))
        try await repository.save(recovered)
        do { _ = try await prepare(meetingID: recovered.id, providerID: config.id); fatalError("missing recovered audio disclosed as complete") }
        catch TranscriptionError.invalidInput {}
        var trimmed = recovered
        // Save as a separate fixture; only the selected range is disclosed.
        trimmed = Meeting(id: UUID(), title: "trimmed recovery fixture", createdAt: .now,
            audio: recovered.audio, audioRevisionID: UUID(), recordingRecovery: recovered.recordingRecovery,
            activeRange: .init(start: 0, end: 1.5))
        try await repository.save(trimmed)
        let validTrim = try await prepare(meetingID: trimmed.id, providerID: config.id)
        precondition(validTrim.request.activeRange == .init(start: 0, end: 1.5))
        let afterRecovery = await client.calls(); precondition(afterRecovery == 1)
        print("Remote disclosure and atomic publication checks passed")
    }
}
