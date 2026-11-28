import Foundation
@main struct ImportAudioStagingCheck {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-import-stage-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let stage = ImportAudioStaging(root: root), (url, fd) = try stage.create(extension: "wav")
        close(fd)
        let unrelated = root.appendingPathComponent("imports/keep.txt")
        try Data("keep".utf8).write(to: unrelated)
        try stage.recover()
        precondition(!FileManager.default.fileExists(atPath: url.path) && FileManager.default.fileExists(atPath: unrelated.path))
        let external = root.appendingPathComponent("external"); try Data("keep".utf8).write(to: external)
        let symlink = root.appendingPathComponent("imports/\(UUID().uuidString).partial.wav")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: external)
        do { try stage.recover(); fatalError("unsafe entry accepted") } catch AudioImportError.storage {}
        let data = try Data(contentsOf: external); precondition(data == Data("keep".utf8))
        print("Audio import staging recovery checks passed")
    }
}
