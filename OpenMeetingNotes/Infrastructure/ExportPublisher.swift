import Darwin
import Foundation

/// Publish a fully prepared private staging file to the user-selected file.
/// A save-panel sandbox grant does not authorize creating sibling files.
nonisolated struct ExportPublisher: Sendable {
    enum PublishError: Error { case invalidDestination, storage }
    let root: URL
    var beforeCommit: @Sendable () throws -> Void = {}
    func publish(source: URL, destination: URL) throws {
        let scoped = destination.startAccessingSecurityScopedResource(); defer { if scoped { destination.stopAccessingSecurityScopedResource() } }
        let parent = destination.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let ownedRoot = root.resolvingSymlinksInPath().standardizedFileURL
        guard parent.path != ownedRoot.path, !parent.path.hasPrefix(ownedRoot.path + "/"),
              source.resolvingSymlinksInPath().standardizedFileURL != destination.resolvingSymlinksInPath().standardizedFileURL,
              !destination.lastPathComponent.isEmpty, destination.lastPathComponent != ".", destination.lastPathComponent != ".." else { throw PublishError.invalidDestination }
        let input = open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard input >= 0 else { throw PublishError.storage }; defer { close(input) }
        var inputInfo = stat(); guard fstat(input, &inputInfo) == 0, (inputInfo.st_mode & S_IFMT) == S_IFREG else { throw PublishError.storage }
        try Task.checkCancellation(); try beforeCommit()
        let output = open(destination.path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else {
            if errno == ELOOP { throw PublishError.invalidDestination }
            throw PublishError.storage
        }
        defer { close(output) }
        var outputInfo = stat()
        guard fstat(output, &outputInfo) == 0, (outputInfo.st_mode & S_IFMT) == S_IFREG, outputInfo.st_nlink == 1,
              !(inputInfo.st_dev == outputInfo.st_dev && inputInfo.st_ino == outputInfo.st_ino) else { throw PublishError.invalidDestination }
        guard ftruncate(output, 0) == 0 else { throw PublishError.storage }
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        while true {
            let count = Darwin.read(input, &buffer, buffer.count)
            guard count >= 0 else { throw PublishError.storage }; if count == 0 { break }
            try buffer.withUnsafeBytes { bytes in
                var offset = 0
                while offset < count {
                    let n = Darwin.write(output, bytes.baseAddress!.advanced(by: offset), count - offset)
                    guard n > 0 else { throw PublishError.storage }; offset += n
                }
            }
        }
        guard fsync(output) == 0 else { throw PublishError.storage }
    }
}
