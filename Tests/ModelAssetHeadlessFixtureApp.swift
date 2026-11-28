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
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("OMN-T018-Fixture")
        do {
            guard let catalogURL = Bundle.main.url(forResource: "model-catalog", withExtension: "json") else { status = "Bundled catalog missing"; return }
            let catalog = try BundledModelCatalog(url: catalogURL).load()
            guard catalog.models.count >= 4 else { status = "Bundled catalog invalid"; return }
            let data = Data("synthetic model fixture".utf8)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let evidence = ModelEvidence(kind: .unknown, description: "unknown", sourceURL: nil, reference: nil)
            let descriptor = LocalModelDescriptor(id: "fixture", name: "Fixture", version: "v1", runtime: "test", integration: .candidate,
                artifact: ModelArtifact(fileName: "model.bin", downloadURL: URL(string: "https://huggingface.co/fixture/resolve/v1/model.bin")!, sizeBytes: Int64(data.count), sha256: digest),
                license: ModelLicense(identifier: "MIT", url: URL(string: "https://example.com/license")!, distributionNotes: "retain"), languages: ["en-US"], modes: [.file], offlineAfterInstall: nil, timing: "unknown", hardware: evidence, speed: evidence, quality: evidence)
            let meetingStore = LocalMeetingRepository(root: root)
            let startup = RecordingStartup(root: root, repository: meetingStore)
            let repository = LocalModelAssetRepository(root: root, downloader: SmallModelFixtureDownloader())
            let service = ModelAssetService(repository: repository, prepareOwnership: { try await startup.prepare() })
            let state = try await service.inventory()
            if state.installed.isEmpty {
                try await service.install(descriptor) { _, _ in }
                try await service.select(modelID: descriptor.id)
                status = "Model fixture installed; relaunch to verify"
            } else {
                guard state.selectedModelID == descriptor.id, state.installed.first?.sha256 == digest else { status = "Model inventory did not persist"; return }
                let lease = try await service.acquire(modelID: descriptor.id)
                guard try Data(contentsOf: lease.url) == data else { status = "Model file did not persist"; return }
                await service.release(lease)
                try await service.remove(modelID: descriptor.id)
                try FileManager.default.removeItem(at: root)
                status = "Model relaunch and cleanup passed"
            }
        } catch { status = "Model fixture failed: \(error)" }
    }
}
@main struct MyApp: App {
    @NSApplicationDelegateAdaptor(ModelFixtureDelegate.self) var delegate
    var body: some Scene { Settings { Text("Model fixture") } }
}
