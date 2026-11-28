import Foundation

/// Read-only borrowed local model fixture; discard intentionally never removes it.
struct BorrowedModelFixture: ModelDownloading {
    let source: URL
    func download(_ url: URL, expectedBytes: Int64, progress: @escaping @Sendable (Int64, Int64) async -> Void) async throws -> URL {
        await progress(expectedBytes, expectedBytes)
        return source
    }
    func discard(_ temporary: URL) async {}
}
@main struct RealModelAssetCheck {
    static func main() async throws {
        let catalogData = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let catalog = try JSONDecoder().decode(ModelCatalog.self, from: catalogData)
        try catalog.validate(allowedDownloadHosts: ["huggingface.co"])
        let descriptor = catalog.models.first { $0.id == "gigaam-v3-rnnt-q8" }!
        let source = URL(fileURLWithPath: CommandLine.arguments[2])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-real-model-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalModelAssetRepository(root: root, downloader: BorrowedModelFixture(source: source))
        try await store.install(descriptor) { _, _ in }
        try await store.select(modelID: descriptor.id)
        let reopened = LocalModelAssetRepository(root: root, downloader: BorrowedModelFixture(source: source))
        let state = try await reopened.inventory()
        precondition(state.selectedModelID == descriptor.id && state.installed.first?.sha256 == descriptor.artifact.sha256)
        let lease = try await reopened.acquire(modelID: descriptor.id)
        precondition(FileManager.default.fileExists(atPath: lease.url.path))
        await reopened.release(lease)
        try await reopened.remove(modelID: descriptor.id)
        let after = try await reopened.inventory()
        precondition(after.installed.isEmpty && FileManager.default.fileExists(atPath: source.path))
        print("Real model asset lifecycle check passed")
    }
}
