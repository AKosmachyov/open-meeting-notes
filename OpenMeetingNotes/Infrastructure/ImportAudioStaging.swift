import Darwin
import Foundation

/// Staged imports are private copies, named with an app-generated UUID and
/// removed after completion or at the next startup under the ownership lease.
nonisolated struct ImportAudioStaging: Sendable {
    let root: URL
    func create(extension ext: String) throws -> (URL, Int32) {
        guard ["wav", "caf", "m4a"].contains(ext) else { throw AudioImportError.unsupported }
        let dir = try openDirectory(); defer { close(dir) }
        let name = UUID().uuidString + ".partial." + ext
        let fd = openat(dir, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw AudioImportError.storage }
        return (root.appendingPathComponent("imports", isDirectory: true).appendingPathComponent(name), fd)
    }
    func discard(_ url: URL) throws {
        let dir = try openDirectory(); defer { close(dir) }
        let name = url.lastPathComponent
        guard validName(name) else { throw AudioImportError.storage }
        if unlinkat(dir, name, 0) != 0 && errno != ENOENT { throw AudioImportError.storage }
    }
    func recover() throws {
        let dir = try openDirectory(); defer { close(dir) }
        let duplicate = dup(dir); guard duplicate >= 0 else { throw AudioImportError.storage }
        guard let directory = fdopendir(duplicate) else { close(duplicate); throw AudioImportError.storage }
        defer { closedir(directory) }
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) } }
            guard validName(name) else { continue }
            var info = stat()
            guard fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw AudioImportError.storage }
            if unlinkat(dir, name, 0) != 0 && errno != ENOENT { throw AudioImportError.storage }
        }
        guard fsync(dir) == 0 else { throw AudioImportError.storage }
    }
    private func validName(_ name: String) -> Bool {
        let components = name.split(separator: ".", omittingEmptySubsequences: false)
        return components.count == 3 && UUID(uuidString: String(components[0])) != nil && components[1] == "partial" && ["wav", "caf", "m4a"].contains(String(components[2]))
    }
    private func openDirectory() throws -> Int32 {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let base = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard base >= 0 else { throw AudioImportError.storage }; defer { close(base) }
        if mkdirat(base, "imports", 0o700) != 0 && errno != EEXIST { throw AudioImportError.storage }
        let dir = openat(base, "imports", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw AudioImportError.storage }
        return dir
    }
}
