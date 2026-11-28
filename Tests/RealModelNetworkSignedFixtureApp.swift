import AppKit
import CryptoKit
import Foundation
import OSLog
import SwiftUI

actor SmallModelFixtureDownloader: ModelDownloading {
    func download(_ url: URL, expectedBytes: Int64, progress: @escaping @Sendable (Int64, Int64) async -> Void) async throws -> URL {
        let data = Data("synthetic model fixture".utf8)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("omn-model-fixture-\(UUID())")
        try data.write(to: url)
        await progress(Int64(data.count), expectedBytes)
        return url
    }
    func discard(_ temporary: URL) { try? FileManager.default.removeItem(at: temporary) }
}

@MainActor final class ModelFixtureDelegate: NSObject, NSApplicationDelegate {
    private var status = "Checking model fixture" {
        didSet { Logger(subsystem: "dev.openmeetingnotes.fixture", category: "models").notice("\(self.status, privacy: .public)") }
    }
    func applicationDidFinishLaunching(_ notification: Notification) { Task { await check(); NSApp.terminate(nil) } }
    @MainActor func check() async {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("OMN-T018-Network-Fixture")
        do {
            guard let catalogURL = Bundle.main.url(forResource: "model-catalog", withExtension: "json") else { status = "Bundled catalog missing"; return }
            let catalog = try BundledModelCatalog(url: catalogURL).load()
            guard catalog.models.count == 2 else { status = "Bundled catalog invalid"; return }
            guard let descriptor = catalog.models.first(where: { $0.id == "gigaam-v3-rnnt-q8" }) else { status = "Catalog model missing"; return }
            let digest = descriptor.artifact.sha256
            let meetingStore = LocalMeetingRepository(root: root)
            let startup = RecordingStartup(root: root, repository: meetingStore)
            let repository = LocalModelAssetRepository(root: root, downloader: URLSessionModelDownloader())
            let service = ModelAssetService(repository: repository, prepareOwnership: { try await startup.prepare() })
            let state = try await service.inventory()
            if state.installed.isEmpty {
                try await service.install(descriptor) { _, _ in }
                try await service.select(modelID: descriptor.id)
                status = "Real model downloaded; relaunch to verify"
            } else {
                guard state.selectedModelID == descriptor.id, state.installed.first?.sha256 == digest else { status = "Model inventory did not persist"; return }
                let lease = try await service.acquire(modelID: descriptor.id)
                guard FileManager.default.fileExists(atPath: lease.url.path) else { status = "Model file did not persist"; return }
                await service.release(lease)
                try await service.remove(modelID: descriptor.id)
                try FileManager.default.removeItem(at: root)
                status = "Real model relaunch and cleanup passed"
            }
        } catch { try? FileManager.default.removeItem(at: root); status = "Real model fixture failed: \(error)" }
    }
}
@main struct MyApp: App {
    @NSApplicationDelegateAdaptor(ModelFixtureDelegate.self) var delegate
    var body: some Scene { Settings { Text("Model fixture") } }
}
