import AppKit
import AVFoundation
import Foundation
import Darwin
import OSLog
import SwiftUI

@MainActor final class InferenceFixtureDelegate: NSObject, NSApplicationDelegate {
    private let logger = Logger(subsystem: "dev.openmeetingnotes.fixture", category: "inference")
    func applicationDidFinishLaunching(_ notification: Notification) { Task { await check(); NSApp.terminate(nil) } }
    func check() async {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("OMN-T019-Fixture")
        var cleanup = false
        defer { if cleanup { try? FileManager.default.removeItem(at: root) } }
        do {
            let catalogURL = Bundle.main.url(forResource: "model-catalog", withExtension: "json")!
            let catalog = try BundledModelCatalog(url: catalogURL).load()
            let descriptor = catalog.models.first { $0.id == "gigaam-v3-rnnt-q8" }!
            let meetings = LocalMeetingRepository(root: root)
            let startup = RecordingStartup(root: root, repository: meetings)
            let repo = LocalModelAssetRepository(root: root, downloader: URLSessionModelDownloader())
            let assets = ModelAssetService(repository: repo, prepareOwnership: { try await startup.prepare() })
            if try await assets.inventory().installed.isEmpty {
                try await assets.install(descriptor) { _, _ in }
                logger.notice("Model installed; restart without network entitlement")
                return
            }
            cleanup = true
            let transcriber = LocalModelFileTranscriber(descriptor: descriptor, assets: assets, repository: meetings)
            let audio = root.appendingPathComponent("audio/fixture.wav")
            try FileManager.default.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard let sample = Bundle.main.url(forResource: "omn-t019-synthetic", withExtension: "wav") else { throw TranscriptionError.invalidInput }
            if !FileManager.default.fileExists(atPath: audio.path) { try FileManager.default.copyItem(at: sample, to: audio) }
            let file = try AVAudioFile(forReading: audio)
            let duration = Double(file.length) / file.processingFormat.sampleRate
            let started = Date()
            let sourceID = UUID(), revision = UUID()
            let result = try await transcriber.transcribe(FileTranscriptionRequest(inputRevisionID: revision,
                chunks: [.init(relativePath: "fixture.wav", sourceID: sourceID, originalRange: .init(start: 7, end: 7 + duration))],
                activeRange: nil, options: .init(languageHints: ["ru-RU"], requireLanguageRestriction: false))) { _ in }
            let joined = result.segments.map(\.text).joined(separator: " ").lowercased()
            let firstCount = joined.components(separatedBy: "проверка").count - 1
            let secondCount = joined.components(separatedBy: "результаты встречи").count - 1
            guard duration > 30, firstCount == 2, secondCount == 2, result.inputRevisionID == revision, result.segments.count >= 2,
                  result.segments.allSatisfy({ $0.sourceID == sourceID && ($0.originalRange == nil || ($0.originalRange!.start >= 7 && $0.originalRange!.end <= 7 + duration + 0.01)) }) else {
                logger.error("Local inference fixture returned invalid result"); return
            }
            var usage = rusage()
            _ = getrusage(RUSAGE_SELF, &usage)
            logger.notice("Long inference fixture passed with \(result.segments.count) segment(s) in \(Date().timeIntervalSince(started)) seconds; process peak RSS \(usage.ru_maxrss) bytes")
        } catch { cleanup = true; logger.error("Local inference fixture failed: \(String(describing: error), privacy: .public)") }
    }
}
@main struct MyApp: App {
    @NSApplicationDelegateAdaptor(InferenceFixtureDelegate.self) var delegate
    var body: some Scene { Settings { Text("Inference fixture") } }
}
