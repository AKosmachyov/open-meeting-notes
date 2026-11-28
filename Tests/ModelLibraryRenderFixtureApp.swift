import AppKit
import Foundation
import OSLog
import SwiftUI

@MainActor final class RenderAssets: ModelLibraryAssets {
    var inventoryValue = ModelInventory.empty
    var fail = false
    var waiting = false
    func inventory() async throws -> ModelInventory { if fail { throw ModelAssetError.storage }; return inventoryValue }
    func install(_ descriptor: LocalModelDescriptor, progress: @escaping @Sendable (Int64, Int64) async -> Void) async throws {
        await progress(1, 2)
        if waiting { try await Task.sleep(for: .seconds(30)) }
        inventoryValue.installed.append(.init(modelID: descriptor.id, version: descriptor.version, sha256: descriptor.artifact.sha256, sizeBytes: descriptor.artifact.sizeBytes))
    }
    func remove(modelID: String) async throws { inventoryValue.installed.removeAll { $0.modelID == modelID } }
}
@MainActor final class RenderDefaults: TranscriptionDefaultsStore {
    var value = TranscriptionDefaults.appleSpeech
    func load() throws -> TranscriptionDefaults { value }
    func save(_ value: TranscriptionDefaults) throws { self.value = value }
}
@MainActor final class RenderFixtureDelegate: NSObject, NSApplicationDelegate {
    let log = Logger(subsystem: "dev.openmeetingnotes.fixture", category: "library-render")
    func applicationDidFinishLaunching(_ notification: Notification) { Task { await check(); NSApp.terminate(nil) } }
    func check() async {
        do {
            let url = Bundle.main.url(forResource: "model-catalog", withExtension: "json")!
            let catalog = try BundledModelCatalog(url: url).load()
            let assets = RenderAssets(), store = RenderDefaults()
            let model = ModelLibraryModel(catalog: { catalog }, assets: assets, store: store, appleAssessment: { "ready" })
            func render() throws {
                let renderer = ImageRenderer(content: ModelLibraryView(model: model).frame(width: 760, height: 640))
                guard let image = renderer.nsImage, image.size.width > 0, image.size.height > 0,
                      let data = image.tiffRepresentation, data.count > 1000 else { throw TranscriptionError.invalidOutput }
            }
            await model.refresh(); try render()
            let descriptor = catalog.models[0]
            assets.waiting = true; model.download(descriptor)
            for _ in 0..<100 { if model.progress ?? 0 > 0 { break }; await Task.yield() }
            guard model.operation == .download(descriptor.id) else { throw TranscriptionError.invalidOutput }
            try render(); model.cancelDownload()
            while model.operation != nil { await Task.yield() }
            assets.waiting = false; model.download(descriptor)
            while model.operation != nil || !model.loaded { await Task.yield() }
            guard model.isInstalled(descriptor) else { throw TranscriptionError.invalidOutput }
            try render()
            assets.fail = true; await model.refresh()
            guard model.error != nil else { throw TranscriptionError.invalidOutput }
            try render()
            log.notice("Model library uninstalled, progress, installed and error states rendered")
        } catch { log.error("Library render fixture failed: \(String(describing: error), privacy: .public)") }
    }
}
@main struct MyApp: App {
    @NSApplicationDelegateAdaptor(RenderFixtureDelegate.self) var delegate
    var body: some Scene { Settings { Text("Render fixture") } }
}
