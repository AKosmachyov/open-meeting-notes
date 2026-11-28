import Foundation

/// A compiled Core ML model is a directory, but each component remains a
/// verified object in the shared asset store. Partial installs are never usable.
@MainActor final class DiarizationModelAssets {
    struct Use: Sendable {
        let directory: URL
        let leases: [ModelUseLease]
    }
    private let assets: ModelAssetService
    private var modifying = false
    init(assets: ModelAssetService) { self.assets = assets }

    func isInstalled(_ model: DiarizationModelDescriptor) async -> Bool {
        guard let inventory = try? await assets.inventory() else { return false }
        return model.components.allSatisfy { component in
            let descriptor = model.componentDescriptor(component)
            return inventory.installed.contains { $0.modelID == descriptor.id && $0.version == model.version &&
                $0.sha256 == component.artifact.sha256 && $0.sizeBytes == component.artifact.sizeBytes }
        }
    }

    func install(_ model: DiarizationModelDescriptor, progress: @escaping @Sendable (Int64, Int64) async -> Void) async throws {
        guard !modifying else { throw ModelAssetError.busy }
        modifying = true; defer { modifying = false }
        try model.validate(allowedDownloadHosts: ["huggingface.co"])
        let total = model.components.reduce(Int64(0)) { $0 + $1.artifact.sizeBytes }
        var completed: Int64 = 0
        for component in model.components {
            try Task.checkCancellation()
            let descriptor = model.componentDescriptor(component)
            let inventory = try await assets.inventory()
            if !inventory.installed.contains(where: { $0.modelID == descriptor.id && $0.version == descriptor.version && $0.sha256 == descriptor.artifact.sha256 && $0.sizeBytes == descriptor.artifact.sizeBytes }) {
                let offset = completed
                try await assets.install(descriptor) { current, _ in await progress(offset + current, total) }
            }
            completed += component.artifact.sizeBytes
            await progress(completed, total)
        }
    }

    func remove(_ model: DiarizationModelDescriptor) async throws {
        guard !modifying else { throw ModelAssetError.busy }
        modifying = true; defer { modifying = false }
        for component in model.components { try await assets.remove(modelID: model.componentDescriptor(component).id) }
    }

    func acquire(_ model: DiarizationModelDescriptor) async throws -> Use {
        try model.validate(allowedDownloadHosts: ["huggingface.co"])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("omn-diarization-\(UUID().uuidString)", isDirectory: true)
        var leases: [ModelUseLease] = []
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            for component in model.components {
                try Task.checkCancellation()
                let lease = try await assets.acquire(modelID: model.componentDescriptor(component).id)
                leases.append(lease)
                guard lease.url.lastPathComponent == component.artifact.sha256 else { throw ModelAssetError.unavailable }
                let destination = directory.appendingPathComponent(component.relativePath)
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try FileManager.default.copyItem(at: lease.url, to: destination)
            }
            return Use(directory: directory, leases: leases)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            for lease in leases { await assets.release(lease) }
            throw error
        }
    }
    func release(_ use: Use) async {
        try? FileManager.default.removeItem(at: use.directory)
        for lease in use.leases { await assets.release(lease) }
    }
}
