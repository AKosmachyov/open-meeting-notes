import Darwin
import Foundation

/// Cooperative process-wide exclusion for recovery and capture. The lease is
/// held for the application's lifetime; the lock file itself is never removed.
nonisolated final class RecordingOwnershipLease: @unchecked Sendable {
    enum LeaseError: Error, Equatable { case inUse, unavailable(Int32) }
    private let descriptor: Int32

    init(root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let directory = open(root.standardizedFileURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw LeaseError.unavailable(errno) }
        defer { close(directory) }
        let file = openat(directory, ".recording.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw LeaseError.unavailable(errno) }
        var info = stat()
        guard fstat(file, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
            close(file); throw LeaseError.unavailable(EINVAL)
        }
        if flock(file, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            close(file)
            if code == EWOULDBLOCK || code == EAGAIN { throw LeaseError.inUse }
            throw LeaseError.unavailable(code)
        }
        descriptor = file
    }

    deinit { close(descriptor) }
}
