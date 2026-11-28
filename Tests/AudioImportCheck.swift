import AVFoundation
import CryptoKit
import Foundation
@main struct AudioImportCheck {
    static func main() async throws {
        guard CommandLine.arguments.count == 4 else { fatalError("wav caf m4a") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-audio-import-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = LocalMeetingRepository(root: root)
        let deletion = DeleteMeeting(store: repository, cancelAndWait: { _ in }, removeOwnedAudio: { id, paths in try OwnedAudioDeletion(root: root).remove(meetingID: id, relativeFiles: paths) })
        let importer = AudioFileImporter(root: root, repository: repository, deletion: deletion)
        for argument in CommandLine.arguments.dropFirst() {
            let url = URL(fileURLWithPath: argument), before = SHA256.hash(data: try Data(contentsOf: url))
            let id = try await importer.run(url: url) { _ in }
            let after = SHA256.hash(data: try Data(contentsOf: url)); precondition(after == before)
            let reopened = LocalMeetingRepository(root: root), meeting = try await reopened.list().first { $0.id == id }!
            precondition(meeting.recordingSession?.state == .finished && meeting.audio.count == 1 && !meeting.audio[0].chunks.isEmpty)
            let chunks = meeting.audio[0].chunks
            var total: Int64 = 0
            for chunk in chunks {
                let file = try AVAudioFile(forReading: root.appendingPathComponent("audio").appendingPathComponent(chunk.relativePath))
                total += file.length
            }
            precondition(total == 48_000 && abs(meeting.recordingSession!.activeDuration - 3) < 0.01)
        }
        let invalid = root.appendingPathComponent("invalid.wav"); try Data("not audio".utf8).write(to: invalid)
        let countBefore = try await repository.list().count
        do { _ = try await importer.run(url: invalid) { _ in }; fatalError("bad file imported") } catch is AudioImportError {}
        let countAfter = try await repository.list().count
        let invalidAfter = try Data(contentsOf: invalid)
        precondition(countBefore == countAfter && invalidAfter == Data("not audio".utf8))
        let imports = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("imports").path)
        precondition(imports.isEmpty)
        print("Audio import checks passed")
    }
}
