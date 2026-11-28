import Foundation

/// nil means Apple Speech. Local models are identified by their stable catalog
/// IDs; the two processing modes deliberately have independent selections.
nonisolated struct TranscriptionDefaults: Codable, Equatable, Sendable {
    var liveModelID: String?
    var fileModelID: String?
    static let appleSpeech = TranscriptionDefaults(liveModelID: nil, fileModelID: nil)

    /// Reconcile only against a successfully loaded authoritative inventory.
    /// Callers must not use an empty substitute when loading the store fails.
    func reconciled(catalog: ModelCatalog, inventory: ModelInventory) -> TranscriptionDefaults {
        func valid(_ id: String?, mode: TranscriptionMode) -> String? {
            guard let id,
                  let descriptor = catalog.models.first(where: { $0.id == id && $0.integration == .available && $0.modes.contains(mode) }),
                  inventory.installed.contains(where: { $0.modelID == id && $0.version == descriptor.version && $0.sha256 == descriptor.artifact.sha256 }) else { return nil }
            return id
        }
        return TranscriptionDefaults(liveModelID: valid(liveModelID, mode: .live), fileModelID: valid(fileModelID, mode: .file))
    }
}

@MainActor protocol TranscriptionDefaultsStore {
    func load() throws -> TranscriptionDefaults
    func save(_ value: TranscriptionDefaults) throws
}
