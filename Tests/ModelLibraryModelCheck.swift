import Foundation

@MainActor final class MemoryDefaults: TranscriptionDefaultsStore {
    var value: TranscriptionDefaults = .appleSpeech
    func load() throws -> TranscriptionDefaults { value }
    func save(_ value: TranscriptionDefaults) throws { self.value = value }
}
@MainActor final class FixtureAssets: ModelLibraryAssets {
    var state = ModelInventory.empty
    var failRead = false
    var blockDownload = false
    func inventory() async throws -> ModelInventory {
        if failRead { throw ModelAssetError.storage }
        return state
    }
    func install(_ model: LocalModelDescriptor, progress: @escaping @Sendable (Int64, Int64) async -> Void) async throws {
        await progress(1, 2)
        if blockDownload { try await Task.sleep(for: .seconds(30)) }
        try Task.checkCancellation()
        state.installed.removeAll { $0.modelID == model.id }
        state.installed.append(.init(modelID: model.id, version: model.version, sha256: model.artifact.sha256, sizeBytes: model.artifact.sizeBytes))
        await progress(2, 2)
    }
    func remove(modelID: String) async throws { state.installed.removeAll { $0.modelID == modelID } }
}
@main struct ModelLibraryModelCheck {
    @MainActor static func waitForOperation(_ model: ModelLibraryModel) async {
        for _ in 0..<1000 {
            if model.operation == nil && model.loaded { return }
            await Task.yield()
        }
        fatalError("operation did not finish")
    }
    @MainActor static func main() async throws {
        let catalog = try JSONDecoder().decode(ModelCatalog.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
        let nemotron = catalog.models.first { $0.id == "nemotron-3.5-asr-q8" }!
        let giga = catalog.models.first { $0.id == "gigaam-v3-rnnt-q8" }!
        let assets = FixtureAssets(), store = MemoryDefaults()
        let model = ModelLibraryModel(catalog: { catalog }, assets: assets, store: store, appleAssessment: { "ready" })
        await model.refresh()
        precondition(model.loaded && model.defaults == .appleSpeech && model.appleStatus == "ready")
        let candidate = catalog.models.first { $0.integration == .candidate }!
        model.download(candidate)
        precondition(model.operation == nil && !model.isQueued(candidate.id))
        model.choose(candidate.id, mode: .file)
        precondition(model.defaults == .appleSpeech && model.error != nil)
        model.choose(nemotron.id, mode: .live)
        precondition(model.defaults == .appleSpeech && model.error != nil)
        model.download(nemotron); await waitForOperation(model)
        model.choose(nemotron.id, mode: .live)
        model.download(giga); await waitForOperation(model)
        model.choose(giga.id, mode: .file)
        precondition(store.value == .init(liveModelID: nemotron.id, fileModelID: giga.id))
        assets.failRead = true
        await model.refresh()
        precondition(!model.loaded && store.value.fileModelID == giga.id)
        assets.failRead = false
        await model.refresh()
        model.remove(giga); await waitForOperation(model)
        precondition(model.defaults == .init(liveModelID: nemotron.id, fileModelID: nil))
        precondition(store.value == model.defaults && model.notice != nil)
        for id in ["gigaam-v3-e2e-ctc", "gigaam-v3-rnnt"] {
            guard let variant = catalog.models.first(where: { $0.id == id }) else { fatalError("Missing GigaAM model") }
            model.download(variant)
            await waitForOperation(model)
            precondition(model.isInstalled(variant))
            model.choose(id, mode: .file)
            await model.refresh()
            precondition(model.defaults == .init(liveModelID: nemotron.id, fileModelID: id))
            model.choose(id, mode: .live)
            precondition(model.error != nil && store.value == model.defaults && model.defaults.liveModelID == nemotron.id)
            model.remove(variant)
            await waitForOperation(model)
            precondition(model.defaults == .init(liveModelID: nemotron.id, fileModelID: nil))
        }
        assets.blockDownload = true
        model.download(giga)
        model.download(nemotron)
        precondition(model.isQueued(nemotron.id))
        model.cancelQueued(nemotron.id)
        precondition(!model.isQueued(nemotron.id))
        model.download(nemotron)
        precondition(model.isQueued(nemotron.id))
        assets.blockDownload = false
        model.cancelDownload()
        await waitForOperation(model)
        precondition(!model.isInstalled(giga) && model.isInstalled(nemotron) && !model.isQueued(nemotron.id))
        print("Model library state checks passed")
    }
}
