import Foundation

private enum TestError: Error { case interrupted }
private func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    precondition(condition(), message)
}

@main struct LocalStorageCheck {
    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("meeting-storage-\(UUID())")
        defer { try? fm.removeItem(at: root) }
        let repository = LocalMeetingRepository(root: root)
        let original = AudioRange(start: 0, end: 120)
        let active = AudioRange(start: 10, end: 90)
        let chunk = AudioChunk(id: UUID(), relativePath: "session/chunk.caf", originalRange: original)
        let transcriptID = UUID()
        var meeting = Meeting(id: UUID(), title: "Test", createdAt: Date(timeIntervalSince1970: 10))
        meeting.audio = [AudioSource(id: UUID(), kind: "microphone", chunks: [chunk])]
        meeting.audioRevisionID = UUID()
        meeting.activeRange = active
        meeting.transcriptRevisions = [TranscriptRevision(id: transcriptID, sourceAudioRevisionID: meeting.audioRevisionID, originalRange: original, text: "hello")]
        meeting.jobs = [ProcessingJob(id: UUID(), state: .running, inputRevisionID: transcriptID, checkpoint: 30)]
        meeting.notes = [GeneratedNotes(id: UUID(), transcriptRevisionID: transcriptID, text: "notes")]
        let series = MeetingSeries(id: UUID(), title: "Daily", participants: [Participant(id: UUID(), name: "Alex")])
        meeting.seriesID = series.id
        try await repository.save(meeting)
        try await repository.saveSeries(series)
        let reopened = LocalMeetingRepository(root: root)
        let restored = try await reopened.list()
        require(restored == [meeting], "Round trip lost meeting or timeline provenance")
        let restoredSeries = try await reopened.listSeries()
        require(restoredSeries == [series], "Series round trip failed")
        let missing = try await reopened.audioURL(for: chunk.relativePath)
        require(missing == nil, "Missing audio should be reported without discarding metadata")
        let audioDir = root.appendingPathComponent("audio/session")
        try fm.createDirectory(at: audioDir, withIntermediateDirectories: true)
        let file = audioDir.appendingPathComponent("chunk.caf")
        try Data([1, 2, 3]).write(to: file)
        let found = try await reopened.audioURL(for: chunk.relativePath)
        require(found == file.resolvingSymlinksInPath(), "Existing audio not found")
        let failing = LocalMeetingRepository(root: root, writeData: { data, destination in
            // Simulate interruption after writing a partial staging file, before replacement.
            try data.prefix(8).write(to: destination.deletingLastPathComponent().appendingPathComponent("interrupted.tmp"))
            throw TestError.interrupted
        })
        meeting.title = "Replacement"
        do { try await failing.save(meeting); fatalError("Expected write failure") } catch TestError.interrupted {}
        let afterFailure = try await reopened.list()
        require(afterFailure == restored, "Failed replacement changed the last valid record")
        meeting.audio[0].chunks[0].relativePath = "../external.caf"
        do { try await reopened.save(meeting); fatalError("Traversal accepted") } catch LocalMeetingRepository.StorageError.invalidAudioPath {}
        let external = fm.temporaryDirectory.appendingPathComponent("external-\(UUID())")
        defer { try? fm.removeItem(at: external) }
        try Data([0]).write(to: external)
        try fm.createSymbolicLink(at: audioDir.appendingPathComponent("escape"), withDestinationURL: external)
        do { _ = try await reopened.audioURL(for: "session/escape"); fatalError("Symlink escape accepted") } catch LocalMeetingRepository.StorageError.invalidAudioPath {}
        let legacyRoot = root.appendingPathComponent("legacy")
        try fm.createDirectory(at: legacyRoot, withIntermediateDirectories: true)
        let legacy = """
        {"version":1,"meetings":[{"id":"\(meeting.id.uuidString)","title":"Legacy","createdAt":0}]}
        """
        try Data(legacy.utf8).write(to: legacyRoot.appendingPathComponent("meetings.json"))
        let legacyRepo = LocalMeetingRepository(root: legacyRoot)
        let migrated = try await legacyRepo.list()
        require(migrated.count == 1 && migrated[0].title == "Legacy" && migrated[0].audio.isEmpty, "Legacy migration failed")
        try await legacyRepo.save(migrated[0])
        let migratedData = try Data(contentsOf: legacyRoot.appendingPathComponent("meetings.json"))
        let json = try JSONSerialization.jsonObject(with: migratedData) as! [String: Any]
        require(json["version"] as? Int == 2, "Migration was not committed on save")
        print("Local storage checks passed")
    }
}
