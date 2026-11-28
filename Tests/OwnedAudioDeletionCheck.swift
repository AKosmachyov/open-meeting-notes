import Foundation

@main struct OwnedAudioDeletionCheck {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("owned-delete-\(UUID())")
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("outside-delete-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: outside) }
        let meeting = UUID(), other = UUID()
        let folder = root.appendingPathComponent("audio/\(meeting)/source")
        let otherFolder = root.appendingPathComponent("audio/\(other)")
        let legacy = root.appendingPathComponent("audio/legacy")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let external = outside.appendingPathComponent("export.caf"), otherFile = otherFolder.appendingPathComponent("keep.caf")
        try Data([1, 2]).write(to: external)
        try Data([3]).write(to: otherFile)
        try Data([4]).write(to: folder.appendingPathComponent("chunk.caf"))
        try Data([5]).write(to: legacy.appendingPathComponent("old.caf"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("outside"), withDestinationURL: outside)
        let deletion = OwnedAudioDeletion(root: root)
        do { try deletion.remove(meetingID: meeting, relativeFiles: ["../outside/export.caf"]); fatalError("Traversal accepted") }
        catch OwnedAudioDeletion.DeletionError.invalidPath {}
        precondition(FileManager.default.fileExists(atPath: folder.appendingPathComponent("chunk.caf").path))
        try FileManager.default.createSymbolicLink(at: legacy.appendingPathComponent("outside"), withDestinationURL: outside)
        do { try deletion.remove(meetingID: meeting, relativeFiles: ["legacy/outside/export.caf"]); fatalError("Symlink traversal accepted") }
        catch OwnedAudioDeletion.DeletionError.unsafeEntry {}
        precondition(FileManager.default.fileExists(atPath: external.path))
        try deletion.remove(meetingID: meeting, relativeFiles: ["legacy/old.caf", "\(meeting)/source/chunk.caf"])
        precondition(!FileManager.default.fileExists(atPath: root.appendingPathComponent("audio/\(meeting)").path))
        precondition(!FileManager.default.fileExists(atPath: legacy.appendingPathComponent("old.caf").path))
        let externalData = try Data(contentsOf: external)
        precondition(externalData == Data([1, 2]))
        precondition(FileManager.default.fileExists(atPath: otherFile.path))
        try deletion.remove(meetingID: meeting, relativeFiles: ["legacy/old.caf"])
        print("Owned audio deletion checks passed")
    }
}
