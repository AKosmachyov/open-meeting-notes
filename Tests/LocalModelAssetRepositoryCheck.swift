import CryptoKit
import Foundation

actor FixtureModelDownloader: ModelDownloading {
    enum Behavior { case success(Data), failure, cancel }
    let behavior: Behavior
    init(_ behavior: Behavior) { self.behavior = behavior }
    func download(_ url: URL, expectedBytes: Int64, progress: @escaping @Sendable (Int64, Int64) async -> Void) async throws -> URL {
        switch behavior {
        case .failure: throw ModelAssetError.downloadFailed
        case .cancel: throw CancellationError()
        case .success(let data):
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("omn-model-download-\(UUID())")
            try data.write(to: temporary)
            await progress(Int64(data.count), expectedBytes)
            return temporary
        }
    }
    func discard(_ temporary: URL) { try? FileManager.default.removeItem(at: temporary) }
}

@main struct LocalModelAssetRepositoryCheck {
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func descriptor(version: String, data: Data, digestOverride: String? = nil, sizeOverride: Int64? = nil) -> LocalModelDescriptor {
        let evidence = ModelEvidence(kind: .unknown, description: "unknown", sourceURL: nil, reference: nil)
        return LocalModelDescriptor(id: "fixture", name: "Fixture", version: version, runtime: "test", integration: .candidate,
            artifact: ModelArtifact(fileName: "model.bin", downloadURL: URL(string: "https://huggingface.co/fixture/resolve/\(version)/model.bin")!, sizeBytes: sizeOverride ?? Int64(data.count), sha256: digestOverride ?? digest(data)),
            license: ModelLicense(identifier: "MIT", url: URL(string: "https://example.com/license")!, distributionNotes: "retain"),
            languages: ["en-US"], modes: [.file], offlineAfterInstall: nil, timing: "unknown", hardware: evidence, speed: evidence, quality: evidence)
    }
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-model-store-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let first = Data("first verified model".utf8), second = Data("second verified model".utf8)
        let v1 = descriptor(version: "v1", data: first), v2 = descriptor(version: "v2", data: second)
        let store = LocalModelAssetRepository(root: root, downloader: FixtureModelDownloader(.success(first)))
        try await store.install(v1) { _, _ in }
        try await store.select(modelID: "fixture")
        let staged = root.appendingPathComponent("models/staging/\(UUID().uuidString).partial")
        let orphan = root.appendingPathComponent("models/objects/\(String(repeating: "f", count: 64))")
        let outside = root.appendingPathComponent("outside.txt")
        try Data("partial".utf8).write(to: staged)
        try Data("external".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: orphan, withDestinationURL: outside)
        try await store.recoverInterruptedWork()
        precondition(!FileManager.default.fileExists(atPath: staged.path) && !FileManager.default.fileExists(atPath: orphan.path) && FileManager.default.fileExists(atPath: outside.path))
        let reopened = LocalModelAssetRepository(root: root, downloader: FixtureModelDownloader(.success(second)))
        var state = try await reopened.inventory()
        precondition(state.selectedModelID == "fixture" && state.installed.first?.version == "v1")
        let lease = try await reopened.acquire(modelID: "fixture")
        do { try await reopened.remove(modelID: "fixture"); fatalError("in-use removal accepted") } catch ModelAssetError.inUse {}
        do { try await reopened.install(v2) { _, _ in }; fatalError("in-use update accepted") } catch ModelAssetError.inUse {}
        await reopened.release(lease)
        let badDigest = descriptor(version: "v2", data: second, digestOverride: String(repeating: "0", count: 64))
        do { try await reopened.install(badDigest) { _, _ in }; fatalError("bad digest accepted") } catch ModelAssetError.digestMismatch {}
        let short = descriptor(version: "v2", data: second, sizeOverride: Int64(second.count + 1))
        do { try await reopened.install(short) { _, _ in }; fatalError("bad size accepted") } catch ModelAssetError.sizeMismatch {}
        let diskFailure = LocalModelAssetRepository(root: root, downloader: FixtureModelDownloader(.success(second)), beforeCommit: { throw ModelAssetError.storage })
        do { try await diskFailure.install(v2) { _, _ in }; fatalError("failed metadata commit accepted") } catch ModelAssetError.storage {}
        state = try await reopened.inventory()
        precondition(state.installed.first?.version == "v1" && state.selectedModelID == "fixture")
        let cancelled = LocalModelAssetRepository(root: root, downloader: FixtureModelDownloader(.cancel))
        do { try await cancelled.install(v2) { _, _ in }; fatalError("cancelled download accepted") } catch ModelAssetError.cancelled {}
        try await reopened.install(v2) { _, _ in }
        state = try await reopened.inventory()
        precondition(state.installed.first?.version == "v2" && state.selectedModelID == "fixture")
        let validLease = try await reopened.acquire(modelID: "fixture")
        await reopened.release(validLease)
        try Data(repeating: 0, count: second.count).write(to: validLease.url)
        do { _ = try await reopened.acquire(modelID: "fixture"); fatalError("corrupt installed model accepted") } catch ModelAssetError.digestMismatch {}
        let other = root.appendingPathComponent("external-export.txt")
        try Data("external".utf8).write(to: other)
        try await reopened.remove(modelID: "fixture")
        state = try await reopened.inventory()
        precondition(state.installed.isEmpty && state.selectedModelID == nil && FileManager.default.fileExists(atPath: other.path))
        let externalDirectory = root.appendingPathComponent("external-directory")
        let unsafeRoot = root.appendingPathComponent("unsafe-root")
        try FileManager.default.createDirectory(at: externalDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: unsafeRoot, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: unsafeRoot.appendingPathComponent("models"), withDestinationURL: externalDirectory)
        let unsafe = LocalModelAssetRepository(root: unsafeRoot, downloader: FixtureModelDownloader(.success(first)))
        do { _ = try await unsafe.inventory(); fatalError("symlinked model directory accepted") } catch ModelAssetError.storage {}
        print("Local model asset checks passed")
    }
}
