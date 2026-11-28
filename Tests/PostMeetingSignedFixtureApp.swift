import AppKit
import AVFoundation
import OSLog
import SwiftUI

@MainActor final class PostMeetingFixtureDelegate: NSObject, NSApplicationDelegate {
    let log = Logger(subsystem: "dev.openmeetingnotes.fixture", category: "post-meeting")
    func applicationDidFinishLaunching(_ notification: Notification) { Task { await check(); NSApp.terminate(nil) } }
    func check() async {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("OMN-T023-Fixture")
        let suite = "dev.openmeetingnotes.t023-fixture"
        let defaults = UserDefaults(suiteName: suite)!
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        do {
            guard let input = Bundle.main.url(forResource: "omn-t023-synthetic", withExtension: "wav") else { throw TranscriptionError.invalidInput }
            let store = LocalMeetingRepository(root: root), id = UUID(), source = UUID(), revision = UUID()
            let folder = root.appendingPathComponent("audio/\(id.uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let copy = folder.appendingPathComponent("sample.wav")
            try FileManager.default.copyItem(at: input, to: copy)
            let original = try Data(contentsOf: copy)
            let audio = try AVAudioFile(forReading: copy)
            let duration = Double(audio.length) / audio.processingFormat.sampleRate
            let range = AudioRange(start: 0, end: duration)
            let chunk = AudioChunk(id: UUID(), relativePath: "\(id.uuidString)/sample.wav", originalRange: range)
            let old = TranscriptRevision(id: UUID(), sourceAudioRevisionID: revision, originalRange: range, text: "old")
            var meeting = Meeting(id: id, title: "Synthetic", createdAt: .now, audio: [.init(id: source, kind: "microphone", chunks: [chunk])], audioRevisionID: revision, activeRange: range, transcriptRevisions: [old])
            meeting.preferredLanguages = ["en-US"]
            try await store.save(meeting)
            let diagnostics = ProcessingDiagnosticsLogger(), runner = TranscriptJobRunner(store: store, diagnostics: diagnostics)
            let use = StartStoredTranscription(repository: store, store: store, runner: runner, transcriber: AppleSpeechFileTranscriber(repository: store), languageDefaults: UserDefaultsLanguagePreferences(defaults: defaults), prepareEngine: { _ in
                guard case .ready = await AppleSpeechAssets().inspect(localeIdentifier: "en-US") else { throw TranscriptionError.assetsMissing }
            })
            let job = try await use(meetingID: id)
            guard await runner.waitUntilStopped([job], timeout: .seconds(30)) else { throw TranscriptionError.interrupted }
            let saved = try await store.list()[0]
            let result = saved.transcriptRevisions.last
            guard saved.jobs.last?.state == .completed, saved.transcriptRevisions.first == old,
                  let result, result.originalRange == range, !result.text.isEmpty,
                  let segments = result.segments, !segments.isEmpty,
                  segments.allSatisfy({ segment in segment.originalRange.map { $0.start >= 0 && $0.end <= duration + 0.1 } ?? true }),
                  try Data(contentsOf: copy) == original else { throw TranscriptionError.invalidOutput }
            log.notice("Post-meeting real Apple Speech published timed output while retaining prior transcript and original audio")
        } catch { log.error("Post-meeting fixture failed: \(String(describing: error), privacy: .public)") }
    }
}
@main struct MyApp: App {
    @NSApplicationDelegateAdaptor(PostMeetingFixtureDelegate.self) var delegate
    var body: some Scene { Settings { Text("Post-meeting fixture") } }
}
