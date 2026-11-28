import AppKit
import Foundation

@main struct MacRecordingFileRevealCheck {
    @MainActor static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("reveal-\(UUID())")
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("outside-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: outside) }
        let meeting = UUID()
        let safe = root.appendingPathComponent("audio/\(meeting)")
        try FileManager.default.createDirectory(at: safe, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let reveal = MacRecordingFileReveal(root: root)
        precondition(reveal.target(meetingID: meeting) == safe.resolvingSymlinksInPath().standardizedFileURL)
        try FileManager.default.removeItem(at: safe)
        precondition(reveal.target(meetingID: meeting) == root.resolvingSymlinksInPath().standardizedFileURL)
        try FileManager.default.createSymbolicLink(at: safe, withDestinationURL: outside)
        precondition(reveal.target(meetingID: meeting) == root.resolvingSymlinksInPath().standardizedFileURL)
        print("Recording file reveal checks passed")
    }
}
