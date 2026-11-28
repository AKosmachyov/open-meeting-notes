import AppKit
import AVFoundation
import Foundation
import Darwin
import OSLog
import SwiftUI
import TranscribeCpp

@MainActor final class InferenceFixtureDelegate: NSObject, NSApplicationDelegate {
    private let logger = Logger(subsystem: "dev.openmeetingnotes.fixture", category: "live-inference")
    func applicationDidFinishLaunching(_ notification: Notification) { Task { await check(); NSApp.terminate(nil) } }
    func check() async {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("OMN-T019-Live-Fixture")
        var stage = "initialization"
        var cleanup = false
        defer { if cleanup { try? FileManager.default.removeItem(at: root) } }
        do {
            let catalogURL = Bundle.main.url(forResource: "model-catalog", withExtension: "json")!
            let catalog = try BundledModelCatalog(url: catalogURL).load()
            let descriptor = catalog.models.first { $0.id == "nemotron-3.5-asr-q8" }!
            let meetings = LocalMeetingRepository(root: root)
            let startup = RecordingStartup(root: root, repository: meetings)
            let repo = LocalModelAssetRepository(root: root, downloader: URLSessionModelDownloader())
            let assets = ModelAssetService(repository: repo, prepareOwnership: { try await startup.prepare() })
            if try await assets.inventory().installed.isEmpty {
                try await assets.install(descriptor) { _, _ in }
                logger.notice("Model installed; restart without network entitlement")
                return
            }
            stage = "native preflight"
            let lease = try await assets.acquire(modelID: descriptor.id)
            do {
                let model = try Model(path: lease.url.path)
                let native = try model.session()
                let stream = try native.stream(RunOptions(timestamps: .auto))
                _ = stream.reset()
                logger.notice("Native live preflight passed")
            } catch {
                logger.error("Native live preflight error: \(String(describing: error), privacy: .public)")
                await assets.release(lease)
                throw error
            }
            await assets.release(lease)
            stage = "starting session"
            let transcriber = LocalModelLiveTranscriber(descriptor: descriptor, assets: assets)
            let audio = root.appendingPathComponent("audio/fixture.wav")
            try FileManager.default.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard let sample = Bundle.main.url(forResource: "omn-t019-synthetic", withExtension: "wav") else { throw TranscriptionError.invalidInput }
            if !FileManager.default.fileExists(atPath: audio.path) { try FileManager.default.copyItem(at: sample, to: audio) }
            let file = try AVAudioFile(forReading: audio)
            let duration = Double(file.length) / file.processingFormat.sampleRate
            let sourceID = UUID(), revision = UUID()
            let samples = try LocalModelAudioReader.read(url: audio, originalRange: .init(start: 0, end: duration), range: .init(start: 0, end: duration))
            let session = try await transcriber.start(.init(inputRevisionID: revision, options: .init(languageHints: ["ru-RU"], requireLanguageRestriction: false)))
            stage = "feeding samples"
            let results = Task { () throws -> [TimedTranscriptSegment] in
                var items: [TimedTranscriptSegment] = []
                for try await item in session.results { items.append(item) }
                return items
            }
            var offset = 0
            while offset < samples.count {
                let next = min(samples.count, offset + 16_000)
                let block = Array(samples[offset..<next])
                // 48 kHz stereo exercises the streaming format conversion.
                let stereo = block.flatMap { [$0, $0, $0, $0, $0, $0] }
                let data = stereo.withUnsafeBytes { Data($0) }
                try await session.append(RecordingAudioBlock(sourceID: sourceID, start: 7 + Double(offset) / 16_000, sampleRate: 48_000, channels: 2, samples: data))
                offset = next
            }
            stage = "finalizing"
            try await session.finish()
            stage = "collecting results"
            let output = try await results.value
            guard output.contains(where: { $0.isFinal && $0.sourceID == sourceID && !$0.text.isEmpty }) else {
                logger.error("Live inference fixture returned invalid result"); return
            }
            stage = "checking interruption and model lease"
            let second = try await transcriber.start(.init(inputRevisionID: UUID(), options: .init(languageHints: [], requireLanguageRestriction: false)))
            do { try await assets.remove(modelID: descriptor.id); throw TranscriptionError.failed }
            catch ModelAssetError.inUse { }
            let block = Array(samples.prefix(min(16_000, samples.count)))
            let data = block.withUnsafeBytes { Data($0) }
            try await second.append(RecordingAudioBlock(sourceID: sourceID, start: 0, sampleRate: 16_000, channels: 1, samples: data))
            do {
                try await second.append(RecordingAudioBlock(sourceID: sourceID, start: 5, sampleRate: 16_000, channels: 1, samples: data))
                throw TranscriptionError.failed
            } catch TranscriptionError.interrupted { }
            stage = "checking cancellation"
            let cancelled = try await transcriber.start(.init(inputRevisionID: UUID(), options: .init(languageHints: [], requireLanguageRestriction: false)))
            await cancelled.cancel()
            do {
                for try await _ in cancelled.results { }
                throw TranscriptionError.failed
            } catch TranscriptionError.cancelled { }
            stage = "checking active cancellation"
            let active = try await transcriber.start(.init(inputRevisionID: UUID(), options: .init(languageHints: [], requireLanguageRestriction: false)))
            let activeData = Array(samples.prefix(min(32_000, samples.count))).withUnsafeBytes { Data($0) }
            let activeTask = Task.detached { try await active.append(RecordingAudioBlock(sourceID: sourceID, start: 0, sampleRate: 16_000, channels: 1, samples: activeData)) }
            try await Task.sleep(for: .milliseconds(5))
            await active.cancel()
            do { try await activeTask.value } catch TranscriptionError.cancelled { } catch TranscriptionError.invalidInput { }
            stage = "checking file mode"
            let fileStart = Date()
            let fileAdapter = LocalModelFileTranscriber(descriptor: descriptor, assets: assets, repository: meetings)
            let request = FileTranscriptionRequest(inputRevisionID: UUID(),
                chunks: [.init(relativePath: "fixture.wav", sourceID: sourceID, originalRange: .init(start: 7, end: 7 + duration))],
                activeRange: nil, options: .init(languageHints: ["ru-RU"], requireLanguageRestriction: false))
            let fileResult = try await fileAdapter.transcribe(request) { _ in }
            guard fileResult.inputRevisionID == request.inputRevisionID,
                  fileResult.segments.contains(where: { $0.sourceID == sourceID && !$0.text.isEmpty }) else { throw TranscriptionError.invalidOutput }
            stage = "checking file cancellation"
            let cancelledFile = Task { try await fileAdapter.transcribe(request) { _ in } }
            cancelledFile.cancel()
            do { _ = try await cancelledFile.value; throw TranscriptionError.failed }
            catch TranscriptionError.cancelled { }
            try await assets.remove(modelID: descriptor.id)
            var usage = rusage()
            _ = getrusage(RUSAGE_SELF, &usage)
            cleanup = true
            logger.notice("Live and file inference, cancellation, interruption and lease checks passed with \(output.count) live snapshot(s); file and checks \(Date().timeIntervalSince(fileStart)) seconds; process peak RSS \(usage.ru_maxrss) bytes")
        } catch { logger.error("Live inference fixture failed at \(stage, privacy: .public): \(String(describing: error), privacy: .public)") }
    }
}
@main struct MyApp: App {
    @NSApplicationDelegateAdaptor(InferenceFixtureDelegate.self) var delegate
    var body: some Scene { Settings { Text("Inference fixture") } }
}
