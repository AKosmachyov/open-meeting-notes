import AppKit
import Foundation
import OSLog
import SwiftUI

@MainActor final class LibraryFixtureDelegate: NSObject, NSApplicationDelegate {
    let log = Logger(subsystem: "dev.openmeetingnotes.fixture", category: "library")
    func applicationDidFinishLaunching(_ notification: Notification) { Task { await check(); NSApp.terminate(nil) } }
    func check() async {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("OMN-T020-Fixture")
        let suite = "dev.openmeetingnotes.t020-fixture"
        let userDefaults = UserDefaults(suiteName: suite)!
        defer { try? FileManager.default.removeItem(at: root); userDefaults.removePersistentDomain(forName: suite) }
        do {
            let url = Bundle.main.url(forResource: "model-catalog", withExtension: "json")!
            let catalog = try BundledModelCatalog(url: url).load()
            let descriptor = catalog.models.first { $0.id == "gigaam-v3-rnnt-q8" }!
            let repository = LocalMeetingRepository(root: root)
            let startup = RecordingStartup(root: root, repository: repository)
            let assets = ModelAssetService(repository: LocalModelAssetRepository(root: root, downloader: URLSessionModelDownloader()), prepareOwnership: { try await startup.prepare() })
            let store = UserDefaultsTranscriptionDefaults(defaults: userDefaults)
            let model = ModelLibraryModel(catalog: { catalog }, assets: assets, store: store, appleAssessment: { "fixture ready" })
            await model.refresh()
            guard model.loaded else { throw TranscriptionError.unavailable }
            model.download(descriptor)
            var sawProgress = false
            while model.operation != nil || !model.loaded {
                if (model.progress ?? 0) > 0 { sawProgress = true }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard model.isInstalled(descriptor) else { throw TranscriptionError.assetsMissing }
            model.choose(descriptor.id, mode: .file)
            guard model.defaults.fileModelID == descriptor.id, model.defaults.liveModelID == nil else { throw TranscriptionError.invalidOutput }
            let reopened = ModelLibraryModel(catalog: { catalog }, assets: assets, store: store, appleAssessment: { "fixture ready" })
            await reopened.refresh()
            guard reopened.defaults.fileModelID == descriptor.id else { throw TranscriptionError.invalidOutput }
            reopened.remove(descriptor)
            while reopened.operation != nil || !reopened.loaded { try await Task.sleep(for: .milliseconds(100)) }
            guard reopened.defaults == .appleSpeech, try store.load() == .appleSpeech else { throw TranscriptionError.invalidOutput }
            log.notice("Library real download, selection, reopen and removal passed; observed progress: \(sawProgress)")
        } catch { log.error("Library fixture failed: \(String(describing: error), privacy: .public)") }
    }
}
@main struct MyApp: App {
    @NSApplicationDelegateAdaptor(LibraryFixtureDelegate.self) var delegate
    var body: some Scene { Settings { Text("Library fixture") } }
}
