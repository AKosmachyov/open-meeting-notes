import Foundation

nonisolated struct InstalledModel: Codable, Equatable, Sendable {
    let modelID: String
    let version: String
    let sha256: String
    let sizeBytes: Int64
}
nonisolated struct ModelInventory: Codable, Equatable, Sendable {
    let schemaVersion: Int
    var installed: [InstalledModel]
    var selectedModelID: String?
    var pendingDeletion: [String]? = nil
    static let empty = ModelInventory(schemaVersion: 1, installed: [], selectedModelID: nil)
}
nonisolated struct ModelUseLease: Hashable, Sendable {
    let id: UUID
    let modelID: String
    let url: URL
}
nonisolated enum ModelAssetError: Error, Equatable, Sendable {
    case invalidCatalog, downloadFailed, untrustedRedirect, invalidResponse, sizeMismatch, digestMismatch
    case storage, unavailable, inUse, busy, cancelled, invalidInventory
}

protocol ModelDownloading: Sendable {
    /// Returns a downloader-owned temporary file; the repository verifies and
    /// copies it into its own staging directory before activation.
    func download(_ url: URL, expectedBytes: Int64,
                  progress: @escaping @Sendable (Int64, Int64) async -> Void) async throws -> URL
    func discard(_ temporary: URL) async
}
protocol ModelAssetRepository: Sendable {
    /// Caller must hold the shared application store ownership lease.
    func recoverInterruptedWork() async throws
    func inventory() async throws -> ModelInventory
    func install(_ descriptor: LocalModelDescriptor, progress: @escaping @Sendable (Int64, Int64) async -> Void) async throws
    func select(modelID: String?) async throws
    func acquire(modelID: String) async throws -> ModelUseLease
    func release(_ lease: ModelUseLease) async
    func remove(modelID: String) async throws
}
