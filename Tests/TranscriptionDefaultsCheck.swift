import Foundation

@main struct TranscriptionDefaultsCheck {
    @MainActor static func main() throws {
        let suite = "omn-defaults-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UserDefaultsTranscriptionDefaults(defaults: defaults)
        let initial = try store.load()
        precondition(initial == .appleSpeech)
        let catalog = try JSONDecoder().decode(ModelCatalog.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
        let nemotron = catalog.models.first { $0.id == "nemotron-3.5-asr-q8" }!
        let giga = catalog.models.first { $0.id == "gigaam-v3-rnnt-q8" }!
        let items = [nemotron, giga].map { InstalledModel(modelID: $0.id, version: $0.version, sha256: $0.artifact.sha256, sizeBytes: $0.artifact.sizeBytes) }
        let inventory = ModelInventory(schemaVersion: 1, installed: items, selectedModelID: nil)
        let selected = TranscriptionDefaults(liveModelID: nemotron.id, fileModelID: giga.id)
        try store.save(selected)
        let reloaded = try UserDefaultsTranscriptionDefaults(defaults: defaults).load()
        precondition(reloaded == selected)
        precondition(selected.reconciled(catalog: catalog, inventory: inventory) == selected)
        let removed = ModelInventory(schemaVersion: 1, installed: [items[0]], selectedModelID: nil)
        precondition(selected.reconciled(catalog: catalog, inventory: removed) == .init(liveModelID: nemotron.id, fileModelID: nil))
        let incompatible = TranscriptionDefaults(liveModelID: giga.id, fileModelID: nemotron.id)
        precondition(incompatible.reconciled(catalog: catalog, inventory: inventory) == .init(liveModelID: nil, fileModelID: nemotron.id))
        defaults.set(Data("invalid".utf8), forKey: "transcriptionDefaults.v1")
        do { _ = try store.load(); fatalError("invalid settings accepted") } catch { }
        print("Independent transcription defaults checks passed")
    }
}
