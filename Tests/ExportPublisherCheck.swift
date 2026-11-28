import Foundation
@main struct ExportPublisherCheck {
    static func main() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("omn-export-publish-\(UUID())")
        let root = base.appendingPathComponent("owned")
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("audio"), withIntermediateDirectories: true)
        let source = root.appendingPathComponent("staged"), dest = base.appendingPathComponent("result.wav")
        try Data("new".utf8).write(to: source); try Data("old".utf8).write(to: dest)
        struct Injected: Error {}
        do { try ExportPublisher(root: root, beforeCommit: { throw Injected() }).publish(source: source, destination: dest); fatalError("failure ignored") } catch is Injected {}
        let old = try Data(contentsOf: dest); precondition(old == Data("old".utf8))
        try ExportPublisher(root: root).publish(source: source, destination: dest)
        let new = try Data(contentsOf: dest); precondition(new == Data("new".utf8))
        let fresh = base.appendingPathComponent("fresh.txt")
        try ExportPublisher(root: root).publish(source: source, destination: fresh)
        let freshData = try Data(contentsOf: fresh); precondition(freshData == Data("new".utf8))
        do { try ExportPublisher(root: root).publish(source: source, destination: root.appendingPathComponent("audio/owned.wav")); fatalError("owned audio destination accepted") } catch ExportPublisher.PublishError.invalidDestination {}
        let metadata = root.appendingPathComponent("meetings.json")
        try Data("metadata".utf8).write(to: metadata)
        do { try ExportPublisher(root: root).publish(source: source, destination: metadata); fatalError("owned metadata destination accepted") } catch ExportPublisher.PublishError.invalidDestination {}
        let retainedMetadata = try Data(contentsOf: metadata)
        precondition(retainedMetadata == Data("metadata".utf8))
        let hardLink = base.appendingPathComponent("hard-link.txt")
        try FileManager.default.linkItem(at: metadata, to: hardLink)
        do { try ExportPublisher(root: root).publish(source: source, destination: hardLink); fatalError("hard-linked destination accepted") } catch ExportPublisher.PublishError.invalidDestination {}
        let stillRetainedMetadata = try Data(contentsOf: metadata); precondition(stillRetainedMetadata == Data("metadata".utf8))
        let alias = base.appendingPathComponent("owned-alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        do { try ExportPublisher(root: root).publish(source: source, destination: alias.appendingPathComponent("meetings.json")); fatalError("owned destination through symlink accepted") } catch ExportPublisher.PublishError.invalidDestination {}
        let link = base.appendingPathComponent("link.wav"); try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dest)
        do { try ExportPublisher(root: root).publish(source: source, destination: link); fatalError("symlink accepted") } catch ExportPublisher.PublishError.invalidDestination {}
        print("Export publisher checks passed")
    }
}
