import AppKit
import Foundation

/// Reveals only the recording's owned folder, or the storage folder if no
/// source file was created before interruption.
@MainActor struct MacRecordingFileReveal {
    let root: URL

    func reveal(meetingID: UUID) {
        NSWorkspace.shared.activateFileViewerSelecting([target(meetingID: meetingID)])
    }

    func target(meetingID: UUID) -> URL {
        let appRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let audioRoot = root.appendingPathComponent("audio", isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        let meetingFolder = audioRoot.appendingPathComponent(meetingID.uuidString, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        var isDirectory: ObjCBool = false
        let safeFolder = audioRoot.path == appRoot.appendingPathComponent("audio").path &&
            meetingFolder.path.hasPrefix(audioRoot.path + "/") &&
            FileManager.default.fileExists(atPath: meetingFolder.path, isDirectory: &isDirectory) && isDirectory.boolValue
        return safeFolder ? meetingFolder : appRoot
    }
}
