import Foundation

@main struct RecordingOwnershipLeaseCheck {
    static func main() throws {
        if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--probe" {
            do { _ = try RecordingOwnershipLease(root: URL(fileURLWithPath: CommandLine.arguments[2])); exit(1) }
            catch RecordingOwnershipLease.LeaseError.inUse { exit(0) }
            catch { exit(2) }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("recording-lease-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        var first: RecordingOwnershipLease? = try RecordingOwnershipLease(root: root)
        precondition(first != nil)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--probe", root.path]
        try child.run()
        child.waitUntilExit()
        precondition(child.terminationStatus == 0, "Another process must not acquire the lease")
        do { _ = try RecordingOwnershipLease(root: root); fatalError("Concurrent owner accepted") }
        catch RecordingOwnershipLease.LeaseError.inUse {}
        first = nil
        do { let next = try RecordingOwnershipLease(root: root); withExtendedLifetime(next) {} }
        try FileManager.default.removeItem(at: root.appendingPathComponent(".recording.lock"))
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent(".recording.lock").path, withDestinationPath: "/dev/null")
        do { _ = try RecordingOwnershipLease(root: root); fatalError("Symlink lock accepted") }
        catch RecordingOwnershipLease.LeaseError.unavailable {}
        print("Recording ownership lease checks passed")
    }
}
