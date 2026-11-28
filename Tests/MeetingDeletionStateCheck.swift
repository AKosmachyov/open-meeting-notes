import Foundation

private enum ExpectedFailure: Error { case write }

@main struct MeetingDeletionStateCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-deletion-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = LocalMeetingRepository(root: root)
        let id = UUID(), revision = UUID(), first = UUID(), second = UUID()
        let initial = Meeting(id: id, title: "Test", createdAt: .now, audioRevisionID: revision)
        try await repo.save(initial)
        try await repo.updateRecordingSession(meetingID: id, revisionID: revision, state: .recording, activeDuration: 0)
        do { _ = try await repo.beginDeletion(meetingID: id); fatalError("Active recording deleted") }
        catch MeetingDeletionError.activeRecording {}
        try await repo.updateRecordingSession(meetingID: id, revisionID: revision, state: .finished, activeDuration: 1)
        try await repo.enqueue(meetingID: id, job: ProcessingJob(id: first, state: .queued, inputRevisionID: revision))
        try await repo.enqueue(meetingID: id, job: ProcessingJob(id: second, state: .queued, inputRevisionID: revision))
        try await repo.start(meetingID: id, jobID: first)
        let failing = LocalMeetingRepository(root: root, writeData: { _, _ in throw ExpectedFailure.write })
        do { _ = try await failing.beginDeletion(meetingID: id); fatalError("Write failure ignored") } catch ExpectedFailure.write {}
        let before = try await repo.list()[0]
        precondition(before.deletionPending != true && before.jobs.first?.state == .running)
        let cancelled = try await repo.beginDeletion(meetingID: id)
        precondition(Set(cancelled) == [first, second])
        let hidden = try await repo.list()
        let pending = try await LocalMeetingRepository(root: root).pendingDeletions()
        precondition(hidden.isEmpty && pending.count == 1 && pending[0].jobs.allSatisfy { $0.state == .cancelled })
        let revisionResult = TranscriptRevision(id: UUID(), sourceAudioRevisionID: revision, originalRange: nil, text: "late")
        do { try await repo.completeTranscript(meetingID: id, jobID: first, revision: revisionResult); fatalError("Late result accepted") }
        catch LocalMeetingRepository.StorageError.deletionPending {}
        do { try await repo.save(initial); fatalError("Stale save accepted") } catch LocalMeetingRepository.StorageError.deletionPending {}
        let repeated = try await repo.beginDeletion(meetingID: id)
        precondition(Set(repeated) == [first, second])
        try await repo.completeDeletion(meetingID: id)
        try await repo.completeDeletion(meetingID: id)
        let remaining = try await LocalMeetingRepository(root: root).pendingDeletions()
        precondition(remaining.isEmpty)
        do { try await repo.save(initial); fatalError("Deleted meeting resurrected") } catch LocalMeetingRepository.StorageError.deletionPending {}
        let sharedRoot = root.appendingPathComponent("shared")
        let sharedRepo = LocalMeetingRepository(root: sharedRoot)
        let owner = UUID(), other = UUID(), ownerRev = UUID(), otherRev = UUID(), sharedID = UUID()
        let sharedChunk = AudioChunk(id: sharedID, relativePath: "legacy/Shared.caf", originalRange: AudioRange(start: 0, end: 1))
        let source = AudioSource(id: UUID(), kind: "microphone", chunks: [sharedChunk])
        try await sharedRepo.save(Meeting(id: owner, title: "Owner", createdAt: .now, audio: [source], audioRevisionID: ownerRev))
        let caseVariant = AudioChunk(id: UUID(), relativePath: "legacy/shared.caf", originalRange: AudioRange(start: 0, end: 1))
        try await sharedRepo.save(Meeting(id: other, title: "Other", createdAt: .now,
            audio: [AudioSource(id: UUID(), kind: "microphone", chunks: [caseVariant])], audioRevisionID: otherRev))
        do { _ = try await sharedRepo.beginDeletion(meetingID: owner); fatalError("Shared reference deleted") }
        catch MeetingDeletionError.sharedAudio {}
        try await sharedRepo.replaceAudio(meetingID: other, expectedRevisionID: otherRev, newRevisionID: UUID(), sources: [], activeRange: nil)
        _ = try await sharedRepo.beginDeletion(meetingID: owner)
        do { try await sharedRepo.save(Meeting(id: UUID(), title: "New", createdAt: .now, audio: [source])); fatalError("New reference during deletion accepted") }
        catch MeetingDeletionError.sharedAudio {}
        let insideDeletedFolder = AudioChunk(id: UUID(), relativePath: "\(owner.uuidString.lowercased())/source/file.caf", originalRange: AudioRange(start: 0, end: 1))
        do { try await sharedRepo.save(Meeting(id: UUID(), title: "New", createdAt: .now,
            audio: [AudioSource(id: UUID(), kind: "microphone", chunks: [insideDeletedFolder])]))
            fatalError("Reference into deleting folder accepted")
        } catch MeetingDeletionError.sharedAudio {}
        // Different in-store paths can resolve to the same owned audio.
        let aliasRoot = root.appendingPathComponent("alias-store")
        let aliasRepo = LocalMeetingRepository(root: aliasRoot)
        let aliasOwner = UUID(), aliasOther = UUID(), aliasChunk = UUID()
        let ownedDir = aliasRoot.appendingPathComponent("audio/\(aliasOwner)/source")
        let aliasDir = aliasRoot.appendingPathComponent("audio/alias")
        try FileManager.default.createDirectory(at: ownedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: aliasDir, withIntermediateDirectories: true)
        let ownedFile = ownedDir.appendingPathComponent("owned.caf")
        try Data([1]).write(to: ownedFile)
        try FileManager.default.createSymbolicLink(at: aliasDir.appendingPathComponent("link.caf"), withDestinationURL: ownedFile)
        let ownedRef = AudioChunk(id: aliasChunk, relativePath: "\(aliasOwner)/source/owned.caf", originalRange: AudioRange(start: 0, end: 1))
        let aliasRef = AudioChunk(id: UUID(), relativePath: "alias/link.caf", originalRange: AudioRange(start: 0, end: 1))
        try await aliasRepo.save(Meeting(id: aliasOwner, title: "Owner", createdAt: .now,
            audio: [AudioSource(id: UUID(), kind: "microphone", chunks: [ownedRef])]))
        try await aliasRepo.save(Meeting(id: aliasOther, title: "Alias", createdAt: .now,
            audio: [AudioSource(id: UUID(), kind: "microphone", chunks: [aliasRef])]))
        do { _ = try await aliasRepo.beginDeletion(meetingID: aliasOwner); fatalError("Symlink alias deleted") }
        catch MeetingDeletionError.sharedAudio {}
        precondition(FileManager.default.fileExists(atPath: ownedFile.path))
        print("Meeting deletion state checks passed")
    }
}
