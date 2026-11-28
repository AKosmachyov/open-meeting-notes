import CryptoKit
import Darwin
import Foundation

/// Model objects are content-addressed and never share the recording tree.
/// Descriptor-relative operations avoid following links inside this store.
actor LocalModelAssetRepository: ModelAssetRepository {
    private enum InventoryWriteError: Error { case committedButUnsynced }
    private let root: URL
    private let downloader: any ModelDownloading
    private let allowedHosts: Set<String>
    private let beforeCommit: @Sendable () throws -> Void
    private var busy: Set<String> = []
    private var leases: [UUID: String] = [:]

    init(root: URL, downloader: any ModelDownloading, allowedHosts: Set<String> = ["huggingface.co"],
         beforeCommit: @escaping @Sendable () throws -> Void = {}) {
        self.root = root.standardizedFileURL
        self.downloader = downloader
        self.allowedHosts = allowedHosts
        self.beforeCommit = beforeCommit
    }

    func inventory() throws -> ModelInventory {
        let dirs = try openDirectories(); defer { dirs.closeAll() }
        var state = try readInventory(dirs.models)
        try cleanPending(&state, dirs: dirs)
        return state
    }

    /// Only call under the shared application ownership lease. Another older
    /// or non-cooperating process is outside that lease's guarantee.
    func recoverInterruptedWork() throws {
        guard busy.isEmpty else { throw ModelAssetError.busy }
        let dirs = try openDirectories(); defer { dirs.closeAll() }
        var state = try readInventory(dirs.models)
        try cleanPending(&state, dirs: dirs)
        for name in try directoryEntries(dirs.staging) {
            guard name.hasSuffix(".partial"), UUID(uuidString: String(name.dropLast(8))) != nil else { continue }
            try unlinkNonDirectory(name, parent: dirs.staging)
        }
        let referenced = Set(state.installed.map(\.sha256))
        for name in try directoryEntries(dirs.objects) where validDigest(name) && !referenced.contains(name) {
            try unlinkNonDirectory(name, parent: dirs.objects)
        }
        guard fsync(dirs.staging) == 0, fsync(dirs.objects) == 0 else { throw ModelAssetError.storage }
    }

    func install(_ descriptor: LocalModelDescriptor, progress: @escaping @Sendable (Int64, Int64) async -> Void) async throws {
        do { try descriptor.validate(allowedDownloadHosts: allowedHosts) } catch { throw ModelAssetError.invalidCatalog }
        guard busy.insert(descriptor.id).inserted else { throw ModelAssetError.busy }
        defer { busy.remove(descriptor.id) }
        guard !leases.values.contains(descriptor.id) else { throw ModelAssetError.inUse }
        let temporary: URL
        do { temporary = try await downloader.download(descriptor.artifact.downloadURL, expectedBytes: descriptor.artifact.sizeBytes, progress: progress) }
        catch is CancellationError { throw ModelAssetError.cancelled }
        catch let error as ModelAssetError { throw error }
        catch { throw ModelAssetError.downloadFailed }
        do {
            try Task.checkCancellation()
            try installDownloaded(temporary, descriptor: descriptor)
            await downloader.discard(temporary)
        } catch {
            await downloader.discard(temporary)
            if error is CancellationError { throw ModelAssetError.cancelled }
            if let typed = error as? ModelAssetError { throw typed }
            throw ModelAssetError.storage
        }
    }

    func select(modelID: String?) throws {
        let dirs = try openDirectories(); defer { dirs.closeAll() }
        var state = try readInventory(dirs.models)
        try cleanPending(&state, dirs: dirs)
        if let modelID, !state.installed.contains(where: { $0.modelID == modelID }) { throw ModelAssetError.unavailable }
        state.selectedModelID = modelID
        try writeInventory(state, at: dirs.models)
    }

    func acquire(modelID: String) throws -> ModelUseLease {
        let dirs = try openDirectories(); defer { dirs.closeAll() }
        var state = try readInventory(dirs.models)
        try cleanPending(&state, dirs: dirs)
        guard let entry = state.installed.first(where: { $0.modelID == modelID }) else { throw ModelAssetError.unavailable }
        try verifyObject(entry, objects: dirs.objects)
        let lease = ModelUseLease(id: UUID(), modelID: modelID, url: root.appendingPathComponent("models/objects/\(entry.sha256)"))
        leases[lease.id] = modelID
        return lease
    }

    func release(_ lease: ModelUseLease) { if leases[lease.id] == lease.modelID { leases.removeValue(forKey: lease.id) } }

    func remove(modelID: String) throws {
        guard !busy.contains(modelID) else { throw ModelAssetError.busy }
        guard !leases.values.contains(modelID) else { throw ModelAssetError.inUse }
        let dirs = try openDirectories(); defer { dirs.closeAll() }
        var state = try readInventory(dirs.models)
        try cleanPending(&state, dirs: dirs)
        guard let item = state.installed.first(where: { $0.modelID == modelID }) else { return }
        state.installed.removeAll { $0.modelID == modelID }
        if state.selectedModelID == modelID { state.selectedModelID = nil }
        if !state.installed.contains(where: { $0.sha256 == item.sha256 }) {
            state.pendingDeletion = Array(Set((state.pendingDeletion ?? []) + [item.sha256])).sorted()
        }
        try writeInventory(state, at: dirs.models)
        try cleanPending(&state, dirs: dirs)
    }

    private func installDownloaded(_ source: URL, descriptor: LocalModelDescriptor) throws {
        let dirs = try openDirectories(); defer { dirs.closeAll() }
        var state = try readInventory(dirs.models)
        try cleanPending(&state, dirs: dirs)
        // A running job keeps the exact version it acquired until released.
        guard !leases.values.contains(descriptor.id) else { throw ModelAssetError.inUse }
        let stageName = UUID().uuidString + ".partial"
        let out = openat(dirs.staging, stageName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard out >= 0 else { throw ModelAssetError.storage }
        defer { close(out); _ = unlinkat(dirs.staging, stageName, 0) }
        let input = open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard input >= 0 else { throw ModelAssetError.storage }
        defer { close(input) }
        var info = stat()
        guard fstat(input, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw ModelAssetError.storage }
        guard info.st_size == descriptor.artifact.sizeBytes else { throw ModelAssetError.sizeMismatch }
        var hash = SHA256(), total: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        while true {
            try Task.checkCancellation()
            let count = read(input, &buffer, buffer.count)
            if count < 0 { throw ModelAssetError.storage }
            if count == 0 { break }
            total += Int64(count)
            guard total <= descriptor.artifact.sizeBytes else { throw ModelAssetError.sizeMismatch }
            hash.update(data: Data(buffer[0..<count]))
            try writeAll(out, bytes: buffer, count: count)
        }
        guard total == descriptor.artifact.sizeBytes else { throw ModelAssetError.sizeMismatch }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == descriptor.artifact.sha256 else { throw ModelAssetError.digestMismatch }
        guard fsync(out) == 0 else { throw ModelAssetError.storage }
        try Task.checkCancellation()
        let object = descriptor.artifact.sha256
        var created = false
        if linkat(dirs.staging, stageName, dirs.objects, object, 0) == 0 { created = true }
        else if errno == EEXIST {
            try verifyObject(InstalledModel(modelID: descriptor.id, version: descriptor.version, sha256: object, sizeBytes: descriptor.artifact.sizeBytes), objects: dirs.objects)
        } else { throw ModelAssetError.storage }
        if created && fsync(dirs.objects) != 0 {
            _ = unlinkat(dirs.objects, object, 0)
            throw ModelAssetError.storage
        }
        let old = state.installed.first { $0.modelID == descriptor.id }
        state.installed.removeAll { $0.modelID == descriptor.id }
        state.installed.append(InstalledModel(modelID: descriptor.id, version: descriptor.version, sha256: object, sizeBytes: descriptor.artifact.sizeBytes))
        state.installed.sort { $0.modelID < $1.modelID }
        if let old, old.sha256 != object, !state.installed.contains(where: { $0.sha256 == old.sha256 }) {
            state.pendingDeletion = Array(Set((state.pendingDeletion ?? []) + [old.sha256])).sorted()
        }
        do { try Task.checkCancellation(); try beforeCommit(); try writeInventory(state, at: dirs.models) }
        catch {
            // Once the rename succeeded, the new manifest may already be
            // visible even if directory synchronization failed. Keep its object.
            if created, !(error is InventoryWriteError) { _ = unlinkat(dirs.objects, object, 0) }
            throw error
        }
        try cleanPending(&state, dirs: dirs)
    }

    private struct Directories {
        let root: Int32, models: Int32, staging: Int32, objects: Int32
        func closeAll() { close(objects); close(staging); close(models); close(root) }
    }
    private func openDirectories() throws -> Directories {
        do { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) } catch { throw ModelAssetError.storage }
        let rootFD = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFD >= 0 else { throw ModelAssetError.storage }
        do {
            let models = try openDirectory("models", parent: rootFD)
            do {
                let staging = try openDirectory("staging", parent: models)
                do { let objects = try openDirectory("objects", parent: models); return Directories(root: rootFD, models: models, staging: staging, objects: objects) }
                catch { close(staging); throw error }
            } catch { close(models); throw error }
        } catch { close(rootFD); throw error }
    }
    private func openDirectory(_ name: String, parent: Int32) throws -> Int32 {
        if mkdirat(parent, name, 0o700) != 0 && errno != EEXIST { throw ModelAssetError.storage }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ModelAssetError.storage }
        return fd
    }
    private func readInventory(_ parent: Int32) throws -> ModelInventory {
        let fd = openat(parent, "inventory.json", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return .empty }
        guard fd >= 0 else { throw ModelAssetError.storage }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 0, info.st_size <= 1_000_000 else { throw ModelAssetError.invalidInventory }
        var data = Data(), bytes = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = read(fd, &bytes, bytes.count)
            if count < 0 { throw ModelAssetError.storage }
            if count == 0 { break }
            data.append(contentsOf: bytes[0..<count])
            if data.count > 1_000_000 { throw ModelAssetError.invalidInventory }
        }
        guard let state = try? JSONDecoder().decode(ModelInventory.self, from: data), state.schemaVersion == 1,
              Set(state.installed.map(\.modelID)).count == state.installed.count,
              state.installed.allSatisfy({ validDigest($0.sha256) && $0.sizeBytes > 0 && safeID($0.modelID) && safeID($0.version) }),
              (state.pendingDeletion ?? []).allSatisfy(validDigest),
              state.selectedModelID.map({ id in state.installed.contains { $0.modelID == id } }) ?? true else { throw ModelAssetError.invalidInventory }
        return state
    }
    private func writeInventory(_ state: ModelInventory, at parent: Int32) throws {
        let data = try JSONEncoder().encode(state), name = ".inventory-\(UUID().uuidString).tmp"
        let fd = openat(parent, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ModelAssetError.storage }
        defer { close(fd); _ = unlinkat(parent, name, 0) }
        try writeAll(fd, bytes: [UInt8](data), count: data.count)
        guard fsync(fd) == 0, renameat(parent, name, parent, "inventory.json") == 0 else { throw ModelAssetError.storage }
        guard fsync(parent) == 0 else { throw InventoryWriteError.committedButUnsynced }
    }
    private func cleanPending(_ state: inout ModelInventory, dirs: Directories) throws {
        guard let pending = state.pendingDeletion, !pending.isEmpty else { return }
        for digest in pending where !state.installed.contains(where: { $0.sha256 == digest }) {
            if unlinkat(dirs.objects, digest, 0) != 0 && errno != ENOENT { throw ModelAssetError.storage }
        }
        guard fsync(dirs.objects) == 0 else { throw ModelAssetError.storage }
        state.pendingDeletion = nil
        try writeInventory(state, at: dirs.models)
    }
    private func verifyObject(_ entry: InstalledModel, objects: Int32) throws {
        guard validDigest(entry.sha256) else { throw ModelAssetError.invalidInventory }
        let fd = openat(objects, entry.sha256, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ModelAssetError.unavailable }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size == entry.sizeBytes else { throw ModelAssetError.unavailable }
        var hash = SHA256(), bytes = [UInt8](repeating: 0, count: 256 * 1024)
        while true {
            let count = read(fd, &bytes, bytes.count)
            if count < 0 { throw ModelAssetError.storage }
            if count == 0 { break }
            hash.update(data: Data(bytes[0..<count]))
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == entry.sha256 else { throw ModelAssetError.digestMismatch }
    }
    private func validDigest(_ digest: String) -> Bool {
        digest.utf8.count == 64 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    private func directoryEntries(_ parent: Int32) throws -> [String] {
        let duplicate = dup(parent)
        guard duplicate >= 0 else { throw ModelAssetError.storage }
        guard let directory = fdopendir(duplicate) else { close(duplicate); throw ModelAssetError.storage }
        defer { closedir(directory) }
        var names: [String] = []
        while true {
            errno = 0
            guard let item = readdir(directory) else {
                if errno != 0 { throw ModelAssetError.storage }
                return names
            }
            let name = withUnsafePointer(to: &item.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name != "." && name != ".." { names.append(name) }
        }
    }
    private func unlinkNonDirectory(_ name: String, parent: Int32) throws {
        var info = stat()
        if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return }
            throw ModelAssetError.storage
        }
        guard (info.st_mode & S_IFMT) != S_IFDIR else { throw ModelAssetError.storage }
        if unlinkat(parent, name, 0) != 0 && errno != ENOENT { throw ModelAssetError.storage }
    }
    private func safeID(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 || $0 == 46 }
    }
    private func writeAll(_ fd: Int32, bytes: [UInt8], count: Int) throws {
        try bytes.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { if count == 0 { return }; throw ModelAssetError.storage }
            var offset = 0
            while offset < count {
                let n = write(fd, base.advanced(by: offset), count - offset)
                guard n > 0 else { throw ModelAssetError.storage }
                offset += n
            }
        }
    }
}
