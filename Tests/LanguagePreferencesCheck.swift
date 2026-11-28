import Foundation

@main struct LanguagePreferencesCheck {
    @MainActor static func main() async throws {
        precondition(TranscriptionVocabulary.terms(in: " Swift \nKubernetes\nMCP\nswift\n\nAcme Corp ") == ["Swift", "Kubernetes", "MCP", "Acme Corp"])
        precondition(TranscriptionVocabulary.terms(in: "\u{0}MCP\r\n") == ["MCP"])
        let suite = "omn-language-test-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UserDefaultsLanguagePreferences(defaults: defaults)
        let initial = try store.load()
        precondition(initial.identifiers.isEmpty)
        try store.save(LanguagePreferences([]))
        let savedSystem = try store.load()
        precondition(savedSystem.identifiers.isEmpty)
        let selected = try LanguagePreferences(["en_US", "ru-RU", "en-us"])
        precondition(selected.identifiers == ["en-US", "ru-RU"])
        try store.save(selected)
        let reloaded = try UserDefaultsLanguagePreferences(defaults: defaults).load()
        precondition(reloaded == selected)
        do { _ = try LanguagePreferences(["not a language"]); fatalError("invalid tag accepted") } catch LanguagePreferences.ValidationError.invalidIdentifier {}
        let inherited = try LanguagePreferences.effective(meetingOverride: nil, defaults: selected)
        let system = try LanguagePreferences.effective(meetingOverride: [], defaults: selected)
        precondition(inherited == selected && system.identifiers.isEmpty)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-language-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = LocalMeetingRepository(root: root)
        let meeting = Meeting(id: UUID(), title: "Fixture", createdAt: .now)
        try await repo.save(meeting)
        try await repo.setMeetingLanguages(id: meeting.id, override: ["ru-RU"])
        try await repo.save(meeting) // A stale metadata snapshot must not erase the override.
        var saved = try await LocalMeetingRepository(root: root).list()[0]
        precondition(saved.preferredLanguages == ["ru-RU"])
        try await repo.setMeetingLanguages(id: meeting.id, override: nil)
        saved = try await LocalMeetingRepository(root: root).list()[0]
        precondition(saved.preferredLanguages == nil)
        // A language edit must not roll back a concurrently committed audio chunk.
        let recordingID = UUID(), revisionID = UUID(), sourceID = UUID(), chunkID = UUID()
        let recording = Meeting(id: recordingID, title: "Recording", createdAt: .now,
                                audio: [AudioSource(id: sourceID, kind: "microphone", chunks: [])], audioRevisionID: revisionID)
        try await repo.save(recording)
        try await repo.updateRecordingSession(meetingID: recordingID, revisionID: revisionID, state: .recording, activeDuration: 0)
        let relative = "\(recordingID.uuidString)/\(sourceID.uuidString)/\(chunkID.uuidString).caf"
        let url = root.appendingPathComponent("audio").appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: url)
        let chunk = AudioChunk(id: chunkID, relativePath: relative, originalRange: AudioRange(start: 0, end: 1))
        try await repo.prepareRecordingChunk(meetingID: recordingID, revisionID: revisionID, pending: PendingRecordingChunk(sourceID: sourceID, sourceKind: "microphone", chunk: chunk, gaps: []))
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await repo.setMeetingLanguages(id: recordingID, override: ["ru-RU"]) }
            group.addTask { try await repo.appendRecordingChunk(meetingID: recordingID, revisionID: revisionID, sourceID: sourceID, sourceKind: "microphone", chunk: chunk, gaps: []) }
            try await group.waitForAll()
        }
        let duringCapture = try await repo.list().first { $0.id == recordingID }!
        precondition(duringCapture.preferredLanguages == ["ru-RU"] && duringCapture.audio.first?.chunks == [chunk] && duringCapture.recordingSession?.state == .recording)
        let check = AssessLanguageAvailability { $0 == "ru-RU" ? .unsupported : .ready }
        let multiple = await check(["en-US", "ru-RU"], systemLanguage: "en-US")
        let unsupported = await check(["ru-RU"], systemLanguage: "en-US")
        precondition(multiple == .ready && unsupported == .unsupported)
        let options = TranscriptionOptions(preferredLanguages: ["ru-RU", "en-US"])
        let appleLanguage = try options.appleSpeechLanguage(systemLanguage: "fr-FR")
        precondition(appleLanguage == "ru-RU" && options.languageHints == ["ru-RU", "en-US"])
        let emptyLanguage = try TranscriptionOptions(preferredLanguages: []).appleSpeechLanguage(systemLanguage: "fr-FR")
        precondition(emptyLanguage == "fr-FR")
        let reversed = try TranscriptionOptions(preferredLanguages: ["en-US", "ru-RU"]).appleSpeechLanguage(systemLanguage: "fr-FR")
        precondition(reversed == "en-US")
        let model = MeetingLanguageModel(meeting: meeting, store: repo, defaults: store, assessment: check,
            loadMeeting: { id in try await repo.list().first { $0.id == id } })
        await model.load()
        precondition(model.usesDefaults && model.selected == selected.identifiers)
        try store.save(LanguagePreferences(["ru-RU", "en-US"]))
        await model.setUsesDefaults(false)
        precondition(!model.usesDefaults && model.selected == ["ru-RU", "en-US"])
        await model.update(["en-US"])
        let override = try await repo.list().first { $0.id == meeting.id }!
        precondition(override.preferredLanguages == ["en-US"])
        await model.update([])
        precondition(model.selected.isEmpty && !model.usesDefaults)
        await model.setUsesDefaults(true)
        precondition(model.usesDefaults && model.selected == ["ru-RU", "en-US"])
        print("Language preference checks passed")
    }
}
