import AVFoundation
import Foundation

private final class FailOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var shouldFail = true
    func write(_ data: Data, to url: URL) throws {
        lock.lock()
        let fail = shouldFail
        shouldFail = false
        lock.unlock()
        if fail { throw CocoaError(.fileWriteUnknown) }
        try data.write(to: url, options: .atomic)
    }
}

@main struct RecordingStartupRecoveryCheck {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-startup-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = LocalMeetingRepository(root: root)
        let meeting = UUID(), revision = UUID(), mic = UUID(), app = UUID(), a = UUID(), b = UUID(), c = UUID(), d = UUID()
        let folderA = root.appendingPathComponent("audio/\(meeting)/\(mic)")
        let folderB = root.appendingPathComponent("audio/\(meeting)/\(app)")
        try FileManager.default.createDirectory(at: folderA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folderB, withIntermediateDirectories: true)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        for url in [folderA.appendingPathComponent("\(a).caf"), folderB.appendingPathComponent("\(b).caf"), folderA.appendingPathComponent("\(c).caf")] {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800)!
            buffer.frameLength = 4_800
            try file.write(from: buffer)
        }
        let chunkA = AudioChunk(id: a, relativePath: "\(meeting)/\(mic)/\(a).caf", originalRange: AudioRange(start: 0, end: 0.1))
        let chunkB = AudioChunk(id: b, relativePath: "\(meeting)/\(app)/\(b).caf", originalRange: AudioRange(start: 0, end: 0.1))
        try await repo.save(Meeting(id: meeting, title: "Interrupted", createdAt: .now, audioRevisionID: revision))
        try await repo.updateRecordingSession(meetingID: meeting, revisionID: revision, state: .recording, activeDuration: 0)
        try await repo.appendRecordingChunk(meetingID: meeting, revisionID: revision, sourceID: mic, sourceKind: "microphone", chunk: chunkA, gaps: [])
        try await repo.appendRecordingChunk(meetingID: meeting, revisionID: revision, sourceID: app, sourceKind: "application", chunk: chunkB, gaps: [])
        let pendingC = AudioChunk(id: c, relativePath: "\(meeting)/\(mic)/\(c).caf", originalRange: AudioRange(start: 0.1, end: 0.2))
        let pendingD = AudioChunk(id: d, relativePath: "\(meeting)/\(app)/\(d).caf", originalRange: AudioRange(start: 0.1, end: 0.2))
        try await repo.prepareRecordingChunk(meetingID: meeting, revisionID: revision,
            pending: PendingRecordingChunk(sourceID: mic, sourceKind: "microphone", chunk: pendingC, gaps: []))
        try await repo.prepareRecordingChunk(meetingID: meeting, revisionID: revision,
            pending: PendingRecordingChunk(sourceID: app, sourceKind: "application", chunk: pendingD, gaps: []))
        try FileManager.default.removeItem(at: folderB.appendingPathComponent("\(b).caf"))
        try Data("broken CAF".utf8).write(to: folderB.appendingPathComponent("\(d).caf"))
        var startup: RecordingStartup? = RecordingStartup(root: root, repository: repo)
        try await startup!.prepare()
        let first = try await repo.list()[0]
        precondition(first.recordingSession?.state == .failed && first.recordingRecovery?.readableChunkIDs == [a, c])
        precondition(first.recordingRecovery?.unavailable.first?.sourceID == app && first.recordingRecovery?.unavailable.first?.reason == .missing)
        precondition(first.audio.count == 2 && first.audio.flatMap(\.chunks).count == 3)
        precondition(first.pendingRecordingChunks?.map(\.chunk.id) == [d], "Missing finalization intent must remain inspectable")
        precondition(first.recordingRecovery?.unavailable.count == 2)
        precondition(first.recordingRecovery?.unavailable.last?.chunkID == d && first.recordingRecovery?.unavailable.last?.reason == .corrupt)
        let competitor = RecordingStartup(root: root, repository: LocalMeetingRepository(root: root))
        do { try await competitor.prepare(); fatalError("Concurrent owner accepted") } catch RecordingPreparationError.storageInUse {}
        startup = nil
        try await competitor.prepare()
        let repeated = try await repo.list()[0]
        precondition(repeated == first, "Repeated startup recovery must not change records")
        let retryRoot = root.appendingPathComponent("retry")
        let seed = LocalMeetingRepository(root: retryRoot)
        let retryMeeting = UUID(), retryRevision = UUID()
        try await seed.save(Meeting(id: retryMeeting, title: "Retry", createdAt: .now, audioRevisionID: retryRevision))
        try await seed.updateRecordingSession(meetingID: retryMeeting, revisionID: retryRevision, state: .recording, activeDuration: 0)
        let failure = FailOnce()
        let retryRepo = LocalMeetingRepository(root: retryRoot, writeData: { data, url in try failure.write(data, to: url) })
        let retryStartup = RecordingStartup(root: retryRoot, repository: retryRepo)
        do { try await retryStartup.prepare(); fatalError("Injected failure ignored") }
        catch RecordingPreparationError.recoveryUnavailable {}
        let beforeRetry = try await seed.list()[0]
        precondition(beforeRetry.recordingSession?.state == .recording && beforeRetry.recordingRecovery == nil)
        try await retryStartup.prepare()
        let afterRetry = try await seed.list()[0]
        precondition(afterRetry.recordingSession?.state == .failed && afterRetry.recordingRecovery != nil)
        let linkRoot = root.appendingPathComponent("link-store")
        let linkRepo = LocalMeetingRepository(root: linkRoot)
        let linkMeeting = UUID(), linkRevision = UUID(), linkSource = UUID(), linkChunk = UUID()
        let linkDirectory = linkRoot.appendingPathComponent("audio/\(linkMeeting)/\(linkSource)")
        let linkFile = linkDirectory.appendingPathComponent("\(linkChunk).caf")
        let outside = root.appendingPathComponent("outside.caf")
        try FileManager.default.createDirectory(at: linkDirectory, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: linkFile)
        try Data([7, 8, 9]).write(to: outside)
        try await linkRepo.save(Meeting(id: linkMeeting, title: "Link", createdAt: .now, audioRevisionID: linkRevision))
        try await linkRepo.updateRecordingSession(meetingID: linkMeeting, revisionID: linkRevision, state: .recording, activeDuration: 0)
        let unsafeChunk = AudioChunk(id: linkChunk, relativePath: "\(linkMeeting)/\(linkSource)/\(linkChunk).caf", originalRange: AudioRange(start: 0, end: 1))
        try await linkRepo.appendRecordingChunk(meetingID: linkMeeting, revisionID: linkRevision, sourceID: linkSource, sourceKind: "microphone", chunk: unsafeChunk, gaps: [])
        try FileManager.default.removeItem(at: linkFile)
        try FileManager.default.createSymbolicLink(at: linkFile, withDestinationURL: outside)
        do { _ = try await linkRepo.audioURL(for: unsafeChunk.relativePath); fatalError("Escaping symlink accepted") }
        catch LocalMeetingRepository.StorageError.invalidAudioPath {}
        let linkStartup = RecordingStartup(root: linkRoot, repository: linkRepo)
        try await linkStartup.prepare()
        let linkRecovered = try await linkRepo.list()[0]
        precondition(linkRecovered.recordingRecovery?.unavailable.first?.reason == .corrupt)
        precondition(linkRecovered.audio.first?.chunks == [unsafeChunk])
        let outsideData = try Data(contentsOf: outside)
        precondition(outsideData == Data([7, 8, 9]))
        print("Recording startup recovery checks passed")
    }
}
