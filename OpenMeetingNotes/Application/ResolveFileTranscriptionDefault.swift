import Foundation

/// Resolves the saved choice only after loading a trustworthy inventory. A
/// transient inventory failure must not erase the user's previous default.
@MainActor struct ResolveFileTranscriptionDefault {
    let store: any TranscriptionDefaultsStore
    let loadCatalog: @MainActor () throws -> ModelCatalog
    let loadInventory: @MainActor () async throws -> ModelInventory
    let local: @MainActor (String) throws -> any FileTranscribing
    let apple: @MainActor () -> any FileTranscribing

    func callAsFunction() async throws -> (engine: any FileTranscribing, isLocal: Bool) {
        let saved = try store.load()
        guard saved.fileModelID != nil else { return (apple(), false) }
        let catalog = try loadCatalog()
        let inventory = try await loadInventory()
        let valid = saved.reconciled(catalog: catalog, inventory: inventory)
        if valid != saved { try store.save(valid) }
        guard let id = valid.fileModelID else { return (apple(), false) }
        return (try local(id), true)
    }
}
