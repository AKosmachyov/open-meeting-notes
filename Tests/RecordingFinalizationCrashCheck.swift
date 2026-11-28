import AVFoundation
import Darwin
import Foundation

/// The child pauses after the real writer finalized the file but before it
/// commits the chunk; the parent kills it and runs the real startup recovery.
private actor PausedFinalCommitter: RecordingChunkCommitting {
    let repository: LocalMeetingRepository
    private var continuation: CheckedContinuation<Void, Never>?
    init(repository: LocalMeetingRepository) { self.repository = repository }
    func prepareRecordingChunk(meetingID: UUID, revisionID: UUID, pending: PendingRecordingChunk) async throws {
        try await repository.prepareRecordingChunk(meetingID: meetingID, revisionID: revisionID, pending: pending)
    }
    func appendRecordingChunk(meetingID: UUID, revisionID: UUID, sourceID: UUID,
                              sourceKind: String, chunk: AudioChunk, gaps: [AudioGap]) async throws {
        FileHandle.standardOutput.write(Data("FINALIZED\n".utf8))
        await withCheckedContinuation { continuation = $0 }
        try await repository.appendRecordingChunk(meetingID: meetingID, revisionID: revisionID,
                                                   sourceID: sourceID, sourceKind: sourceKind, chunk: chunk, gaps: gaps)
    }
    func appendRecordingGaps(meetingID: UUID, revisionID: UUID, sourceID: UUID,
                             sourceKind: String, gaps: [AudioGap]) async throws {
        try await repository.appendRecordingGaps(meetingID: meetingID, revisionID: revisionID,
                                                  sourceID: sourceID, sourceKind: sourceKind, gaps: gaps)
    }
}

@main struct RecordingFinalizationCrashCheck {
    @MainActor static func main() async throws {
        if CommandLine.arguments.count == 6 && CommandLine.arguments[1] == "--child" {
            let root = URL(fileURLWithPath: CommandLine.arguments[2])
            let meeting = UUID(uuidString: CommandLine.arguments[3])!
            let revision = UUID(uuidString: CommandLine.arguments[4])!
            let source = UUID(uuidString: CommandLine.arguments[5])!
            let lease = try RecordingOwnershipLease(root: root)
            let repo = LocalMeetingRepository(root: root)
            let committer = PausedFinalCommitter(repository: repo)
            let writer = RecordingChunkWriter(root: root, meetingID: meeting, revisionID: revision,
                sourceID: source, sourceKind: "microphone", committer: committer)
            let audio = RecordingAudioBlock(sourceID: source, start: 0, sampleRate: 8_000, channels: 1,
                                             samples: Data(count: 800 * MemoryLayout<Float>.size))
            try await writer.append(audio)
            try await writer.finish(at: 0.1)
            withExtendedLifetime(lease) {}
            fatalError("Parent did not terminate child")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("finalization-crash-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), revision = UUID(), source = UUID()
        let repo = LocalMeetingRepository(root: root)
        try await repo.save(Meeting(id: id, title: "Finalization", createdAt: .now, audioRevisionID: revision))
        try await repo.updateRecordingSession(meetingID: id, revisionID: revision, state: .recording, activeDuration: 0)
        let child = Process(), pipe = Pipe()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--child", root.path, id.uuidString, revision.uuidString, source.uuidString]
        child.standardOutput = pipe
        try child.run()
        let message = try pipe.fileHandleForReading.read(upToCount: 10) ?? Data()
        guard String(data: message, encoding: .utf8) == "FINALIZED\n" else {
            if child.isRunning { child.terminate() }
            fatalError("Child did not reach finalization boundary")
        }
        let before = try await repo.list()[0]
        precondition(before.audio.first?.chunks.isEmpty == true && before.pendingRecordingChunks?.count == 1)
        kill(child.processIdentifier, SIGKILL)
        child.waitUntilExit()
        let startup = RecordingStartup(root: root, repository: repo)
        try await startup.prepare()
        let recovered = try await repo.list()[0]
        precondition(recovered.recordingSession?.state == .failed && recovered.audio.first?.chunks.count == 1)
        precondition(recovered.pendingRecordingChunks?.isEmpty == true && recovered.recordingRecovery?.readableChunkIDs.count == 1)
        precondition(abs(recovered.audio[0].chunks[0].originalRange.end - 0.1) < 0.000001)
        let audioURL = try await repo.audioURL(for: recovered.audio[0].chunks[0].relativePath)!
        let player = try AVAudioPlayer(contentsOf: audioURL)
        precondition(player.prepareToPlay() && player.play(), "Recovered audio must be playable")
        player.stop()
        try await startup.prepare()
        let repeated = try await repo.list()[0]
        precondition(repeated == recovered)
        print("Finalization crash recovery checks passed")
    }
}
