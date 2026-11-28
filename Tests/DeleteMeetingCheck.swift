import Foundation

private enum Injected: Error { case stillStopping }
private actor CancellationGate {
    private var fail = true
    func cancel(_ ids: [UUID]) throws {
        if fail { fail = false; throw Injected.stillStopping }
    }
}

@main struct DeleteMeetingCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("delete-meeting-\(UUID())")
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("export-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let export = outside.appendingPathComponent("export.caf")
        try Data([4, 2]).write(to: export)
        let repo = LocalMeetingRepository(root: root)
        let id = UUID(), other = UUID(), revision = UUID(), source = UUID(), chunkID = UUID(), jobID = UUID()
        let folder = root.appendingPathComponent("audio/\(id)/\(source)")
        let otherFolder = root.appendingPathComponent("audio/\(other)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherFolder, withIntermediateDirectories: true)
        try Data([1]).write(to: folder.appendingPathComponent("\(chunkID).caf"))
        try Data([2]).write(to: otherFolder.appendingPathComponent("keep.caf"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("external"), withDestinationURL: outside)
        let chunk = AudioChunk(id: chunkID, relativePath: "\(id)/\(source)/\(chunkID).caf", originalRange: AudioRange(start: 0, end: 1))
        try await repo.save(Meeting(id: id, title: "Delete", createdAt: .now,
            audio: [AudioSource(id: source, kind: "microphone", chunks: [chunk])], audioRevisionID: revision))
        try await repo.enqueue(meetingID: id, job: ProcessingJob(id: jobID, state: .queued, inputRevisionID: revision))
        let gate = CancellationGate()
        let useCase = DeleteMeeting(store: repo, cancelAndWait: { ids in try await gate.cancel(ids) },
            removeOwnedAudio: { id, paths in try OwnedAudioDeletion(root: root).remove(meetingID: id, relativeFiles: paths) })
        do { try await useCase(meetingID: id); fatalError("Cancellation failure ignored") } catch Injected.stillStopping {}
        let pending = try await repo.pendingDeletions()
        precondition(pending.count == 1 && pending[0].jobs[0].state == .cancelled)
        precondition(FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(chunkID).caf").path))
        let reopened = LocalMeetingRepository(root: root)
        let retry = DeleteMeeting(store: reopened, cancelAndWait: { _ in },
            removeOwnedAudio: { id, paths in try OwnedAudioDeletion(root: root).remove(meetingID: id, relativeFiles: paths) })
        try await retry.finishPending()
        try await retry.finishPending()
        let remaining = try await reopened.pendingDeletions()
        precondition(remaining.isEmpty && !FileManager.default.fileExists(atPath: root.appendingPathComponent("audio/\(id)").path))
        precondition(FileManager.default.fileExists(atPath: otherFolder.appendingPathComponent("keep.caf").path))
        let exportData = try Data(contentsOf: export)
        precondition(exportData == Data([4, 2]))
        print("Delete meeting checks passed")
    }
}
