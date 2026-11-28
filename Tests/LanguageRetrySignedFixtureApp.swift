import AVFoundation
import SwiftUI

/// Synthetic, isolated signed-app check: a meeting override reaches the real engine.
@main struct MyApp: App {
    @State private var status = "Running language retry check"
    var body: some Scene { WindowGroup("Language Retry Check") {
        Text(status).frame(width: 500, height: 160).task { await check() }
    } }
    @MainActor func check() async {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("OMN-T016-Retry-Fixture")
        let suite = "dev.openmeetingnotes.t016-retry-fixture"
        let defaults = UserDefaults(suiteName: suite)!
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        do {
            guard let input = Bundle.main.url(forResource: "OMNSyntheticSpeechFixture", withExtension: "aiff") else { status = "Missing fixture"; return }
            let store = LocalMeetingRepository(root: root), id = UUID(), source = UUID(), revision = UUID(), job = UUID()
            let folder = root.appendingPathComponent("audio/\(id.uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let copy = folder.appendingPathComponent("sample.aiff")
            try FileManager.default.copyItem(at: input, to: copy)
            let file = try AVAudioFile(forReading: copy)
            let duration = Double(file.length) / file.processingFormat.sampleRate
            let chunk = AudioChunk(id: UUID(), relativePath: "\(id.uuidString)/sample.aiff", originalRange: AudioRange(start: 0, end: duration))
            var meeting = Meeting(id: id, title: "Fixture", createdAt: .now, audio: [AudioSource(id: source, kind: "microphone", chunks: [chunk])], audioRevisionID: revision, jobs: [ProcessingJob(id: job, state: .failed, inputRevisionID: revision)])
            meeting.preferredLanguages = ["en-US"]
            try await store.save(meeting)
            let preferences = UserDefaultsLanguagePreferences(defaults: defaults)
            try preferences.save(LanguagePreferences(["ru-RU"]))
            let diagnostics = ProcessingDiagnosticsLogger(), runner = TranscriptJobRunner(store: store, diagnostics: diagnostics)
            let useCase = RetryStoredTranscription(repository: store, store: store, runner: runner, diagnostics: diagnostics,
                transcriber: AppleSpeechFileTranscriber(repository: store), languageDefaults: preferences, prepareEngine: { languages in
                    guard languages.identifiers == ["en-US"] else { throw TranscriptionError.invalidInput }
                    guard case .ready = await AppleSpeechAssets().inspect(localeIdentifier: "en-US") else { throw TranscriptionError.assetsMissing }
                })
            try await useCase(meetingID: id, jobID: job)
            let queued = try await store.list()[0].jobs.last!.id
            guard await runner.waitUntilStopped([queued], timeout: .seconds(30)) else { status = "Retry timed out"; return }
            let saved = try await store.list()[0]
            let text = saved.transcriptRevisions.last?.text.lowercased() ?? ""
            status = saved.jobs.last?.state == .completed && (text.contains("test") || text.contains("meeting")) ? "Language retry check passed" : "Language retry check failed"
        } catch { status = "Language retry check failed: \(error)" }
    }
}
