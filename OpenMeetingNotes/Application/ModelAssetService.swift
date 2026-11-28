import Foundation

/// Acquires the existing app-store lease before recovery or model operations.
/// Failures remain in the model feature and do not stop audio capture.
@MainActor final class ModelAssetService {
    private let repository: any ModelAssetRepository
    private let prepareOwnership: @MainActor () async throws -> Void
    private var preparation: Task<Void, any Error>?
    private var prepared = false

    init(repository: any ModelAssetRepository, prepareOwnership: @escaping @MainActor () async throws -> Void) {
        self.repository = repository
        self.prepareOwnership = prepareOwnership
    }
    func prepare() async throws {
        if prepared { return }
        if let preparation { return try await preparation.value }
        let task = Task {
            try await prepareOwnership()
            try await repository.recoverInterruptedWork()
        }
        preparation = task
        do { try await task.value; prepared = true; preparation = nil }
        catch { preparation = nil; throw error }
    }
    func inventory() async throws -> ModelInventory { try await prepare(); return try await repository.inventory() }
    func install(_ descriptor: LocalModelDescriptor, progress: @escaping @Sendable (Int64, Int64) async -> Void) async throws {
        try await prepare(); try await repository.install(descriptor, progress: progress)
    }
    func select(modelID: String?) async throws { try await prepare(); try await repository.select(modelID: modelID) }
    func acquire(modelID: String) async throws -> ModelUseLease { try await prepare(); return try await repository.acquire(modelID: modelID) }
    func release(_ lease: ModelUseLease) async { await repository.release(lease) }
    func remove(modelID: String) async throws { try await prepare(); try await repository.remove(modelID: modelID) }
}
