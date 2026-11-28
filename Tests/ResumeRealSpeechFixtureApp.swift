import AppKit
import AVFoundation
import OSLog
import SwiftUI

actor PausingRealSpeech: CheckpointingFileTranscribing {
    let underlying: AppleSpeechFileTranscriber
    private var didPause = false
    nonisolated let checkpointEngineID = "apple-speech-file"
    nonisolated var checkpointEngineVersion: String { ProcessInfo.processInfo.operatingSystemVersionString }
    init(store: LocalMeetingRepository) { underlying = AppleSpeechFileTranscriber(repository: store) }
    func capabilities() async -> TranscriptionCapabilities { await underlying.capabilities() }
    func transcribe(_ request: FileTranscriptionRequest, progress: @escaping @Sendable (TranscriptionProgress) async -> Void) async throws -> TranscriptionOutput {
        try await underlying.transcribe(request, progress: progress)
    }
    func transcribe(_ request: FileTranscriptionRequest, progress: @escaping @Sendable (TranscriptionProgress) async -> Void, finalized: @escaping @Sendable (TimedTranscriptSegment) async -> Void) async throws -> TranscriptionOutput {
        try await underlying.transcribe(request, progress: progress) { segment in
            await self.stage(segment, finalized: finalized)
        }
    }
    private func stage(_ segment: TimedTranscriptSegment, finalized: @escaping @Sendable (TimedTranscriptSegment) async -> Void) async {
        await finalized(segment)
        // Pause at a later sentence so the resumed request starts in the middle
        // of the recording and must actually reconcile its overlap.
        if !didPause, (segment.originalRange?.end ?? 0) > 8 {
            didPause = true
            try? await Task.sleep(for: .seconds(300))
        }
    }
}
@MainActor final class ResumeRealSpeechDelegate: NSObject, NSApplicationDelegate {
    let log = Logger(subsystem: "dev.openmeetingnotes.fixture", category: "resume-real")
    func applicationDidFinishLaunching(_ notification: Notification) { Task { await check() } }
    func check() async {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("OMN-T024-Resume-Fixture")
        let suite = "dev.openmeetingnotes.t024-fixture"
        let defaults = UserDefaults(suiteName: suite)!
        let store = LocalMeetingRepository(root: root)
        let diagnostics = ProcessingDiagnosticsLogger(), runner = TranscriptJobRunner(store: store, diagnostics: diagnostics)
        let preferences = UserDefaultsLanguagePreferences(defaults: defaults)
        do {
            if CommandLine.arguments.contains("--resume-fixture") {
                defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
                try await store.recoverInterruptedProcessing()
                let meeting = try await store.list()[0], oldJob = meeting.jobs.last!
                guard oldJob.failure == .interrupted, let checkpoint = oldJob.resumeCheckpoint,
                      let position = checkpoint.positions.first?.originalTime else { throw TranscriptionError.invalidOutput }
                let restart = try TranscriptOverlapReconciler.restartTime(for: checkpoint.finalizedSegments, checkpoint: position, sourceStart: 0)
                log.notice("RESUME_TIMING: checkpoint=\(position, privacy: .public) restart=\(restart, privacy: .public) segments=\(checkpoint.finalizedSegments.count, privacy: .public)")
                guard restart > 0 else { throw TranscriptionError.invalidOutput }
                let engine = AppleSpeechFileTranscriber(repository: store)
                let use = ResumeStoredTranscription(repository: store, store: store, processingStore: store, runner: runner, transcriber: engine, languageDefaults: preferences, prepareEngine: { _ in })
                let newJob = try await use(meetingID: meeting.id, jobID: oldJob.id)
                guard await runner.waitUntilStopped([newJob], timeout: .seconds(45)) else { throw TranscriptionError.interrupted }
                let result = try await store.list()[0]
                let baseline = try String(contentsOf: root.appendingPathComponent("baseline.txt"), encoding: .utf8)
                func clean(_ value: String) -> String { value.lowercased().filter { $0.isLetter || $0.isNumber } }
                log.notice("RESUME_STATE: state=\(result.jobs.last?.state.rawValue ?? "none", privacy: .public) failure=\(result.jobs.last?.failure?.rawValue ?? "none", privacy: .public) segments=\(result.transcriptRevisions.last?.segments?.count ?? -1, privacy: .public)")
                guard result.jobs.last?.state == .completed,
                      let actual = result.transcriptRevisions.last?.text, clean(actual) == clean(baseline),
                      result.transcriptRevisions.first?.text == "previous" else { throw TranscriptionError.invalidOutput }
                log.notice("RESUME_REAL_PASSED: process termination and resume matched uninterrupted synthetic speech")
                NSApp.terminate(nil)
                return
            }
            try? FileManager.default.removeItem(at: root)
            try preferences.save(LanguagePreferences(["en-US"]))
            guard let input = Bundle.main.url(forResource: "omn-t024-long", withExtension: "wav") else { throw TranscriptionError.invalidInput }
            let meetingID = UUID(), sourceID = UUID(), revisionID = UUID()
            let folder = root.appendingPathComponent("audio/\(meetingID.uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let copy = folder.appendingPathComponent("sample.wav"); try FileManager.default.copyItem(at: input, to: copy)
            let file = try AVAudioFile(forReading: copy), duration = Double(file.length) / file.processingFormat.sampleRate
            let range = AudioRange(start: 0, end: duration)
            let chunk = AudioChunk(id: UUID(), relativePath: "\(meetingID.uuidString)/sample.wav", originalRange: range)
            let previous = TranscriptRevision(id: UUID(), sourceAudioRevisionID: revisionID, originalRange: range, text: "previous")
            try await store.save(Meeting(id: meetingID, title: "Synthetic", createdAt: .now, audio: [.init(id: sourceID, kind: "microphone", chunks: [chunk])], audioRevisionID: revisionID, activeRange: range, transcriptRevisions: [previous]))
            let engine = AppleSpeechFileTranscriber(repository: store)
            let req = FileTranscriptionRequest(inputRevisionID: revisionID, chunks: [.init(relativePath: chunk.relativePath, sourceID: sourceID, originalRange: range)], activeRange: range, options: .init(languageHints: ["en-US"], requireLanguageRestriction: false))
            let baseline = try await engine.transcribe(req) { _ in }
            guard !baseline.segments.isEmpty else { throw TranscriptionError.invalidOutput }
            try baseline.segments.map(\.text).joined(separator: " ").write(to: root.appendingPathComponent("baseline.txt"), atomically: true, encoding: .utf8)
            let use = StartStoredTranscription(repository: store, store: store, runner: runner, transcriber: PausingRealSpeech(store: store), languageDefaults: preferences, prepareEngine: { _ in })
            _ = try await use(meetingID: meetingID)
            for _ in 0..<1000 {
                if let cp = try await store.list()[0].jobs.last?.resumeCheckpoint, (cp.positions.first?.originalTime ?? 0) > 8 {
                    log.notice("RESUME_FIXTURE_READY: later finalized sentence durably staged")
                    return
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw TranscriptionError.interrupted
        } catch {
            log.error("RESUME_REAL_FAILED: \(String(describing: error), privacy: .public)")
            NSApp.terminate(nil)
        }
    }
}
@main struct MyApp: App {
    @NSApplicationDelegateAdaptor(ResumeRealSpeechDelegate.self) var delegate
    var body: some Scene { Settings { Text("Resume fixture") } }
}
