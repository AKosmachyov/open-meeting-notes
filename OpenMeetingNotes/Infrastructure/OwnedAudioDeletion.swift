import Darwin
import Foundation

/// Removes only entries below the app-owned audio directory. Directory
/// descriptors and O_NOFOLLOW prevent traversal through symlinks; external
/// exports are never used as deletion targets.
nonisolated struct OwnedAudioDeletion: Sendable {
    enum DeletionError: Error, Equatable {
        case invalidPath, unsafeEntry
        case posix(Int32)
    }
    let root: URL

    func remove(meetingID: UUID, relativeFiles: [String]) throws {
        let paths = try relativeFiles.map(Self.components)
        let rootFD = open(
            root.standardizedFileURL.path,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        )
        guard rootFD >= 0 else { throw DeletionError.posix(errno) }
        defer { close(rootFD) }
        let audioFD = openat(
            rootFD,
            "audio",
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        )
        if audioFD < 0 && errno == ENOENT { return }
        guard audioFD >= 0 else { throw DeletionError.unsafeEntry }
        defer { close(audioFD) }
        var rootInfo = stat()
        guard fstat(audioFD, &rootInfo) == 0 else {
            throw DeletionError.posix(errno)
        }
        for path in paths where path.first != meetingID.uuidString {
            try Self.removeFile(path, in: audioFD, device: rootInfo.st_dev)
        }
        try Self.removeEntry(
            meetingID.uuidString,
            in: audioFD,
            device: rootInfo.st_dev
        )
    }

    private static func components(_ path: String) throws -> [String] {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init)
        guard !path.isEmpty, !path.hasPrefix("/"), !parts.isEmpty,
            !parts.contains(where: {
                $0.isEmpty || $0 == "." || $0 == ".." || $0.utf8.contains(0)
            })
        else {
            throw DeletionError.invalidPath
        }
        return parts
    }

    private static func removeFile(
        _ path: [String],
        in root: Int32,
        device: dev_t
    ) throws {
        var current = dup(root)
        guard current >= 0 else { throw DeletionError.posix(errno) }
        defer { close(current) }
        for part in path.dropLast() {
            let next = openat(
                current,
                part,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            )
            if next < 0 && errno == ENOENT { return }
            guard next >= 0 else { throw DeletionError.unsafeEntry }
            var info = stat()
            guard fstat(next, &info) == 0, info.st_dev == device else {
                close(next)
                throw DeletionError.unsafeEntry
            }
            close(current)
            current = next
        }
        guard let leaf = path.last else { throw DeletionError.invalidPath }
        var info = stat()
        if fstatat(current, leaf, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return }
            throw DeletionError.posix(errno)
        }
        guard (info.st_mode & S_IFMT) != S_IFDIR else {
            throw DeletionError.unsafeEntry
        }
        if unlinkat(current, leaf, 0) != 0 && errno != ENOENT {
            throw DeletionError.posix(errno)
        }
    }

    private static func removeEntry(
        _ name: String,
        in parent: Int32,
        device: dev_t
    ) throws {
        var info = stat()
        if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return }
            throw DeletionError.posix(errno)
        }
        guard info.st_dev == device else { throw DeletionError.unsafeEntry }
        if (info.st_mode & S_IFMT) != S_IFDIR {
            if unlinkat(parent, name, 0) != 0 && errno != ENOENT {
                throw DeletionError.posix(errno)
            }
            return
        }
        let child = openat(
            parent,
            name,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        )
        guard child >= 0 else { throw DeletionError.unsafeEntry }
        defer { close(child) }
        var opened = stat()
        guard fstat(child, &opened) == 0, opened.st_dev == info.st_dev,
            opened.st_ino == info.st_ino
        else { throw DeletionError.unsafeEntry }
        let duplicate = dup(child)
        guard duplicate >= 0 else { throw DeletionError.posix(errno) }
        guard let directory = fdopendir(duplicate) else {
            let code = errno
            close(duplicate)
            throw DeletionError.posix(code)
        }
        defer { closedir(directory) }
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { throw DeletionError.posix(errno) }
                break
            }
            let item = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(
                    to: CChar.self,
                    capacity: Int(MAXNAMLEN) + 1
                ) { String(cString: $0) }
            }
            if item != "." && item != ".." {
                try removeEntry(item, in: child, device: device)
            }
        }
        var current = stat()
        guard fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
            current.st_dev == opened.st_dev, current.st_ino == opened.st_ino
        else { throw DeletionError.unsafeEntry }
        if unlinkat(parent, name, AT_REMOVEDIR) != 0 && errno != ENOENT {
            throw DeletionError.posix(errno)
        }
    }
}
