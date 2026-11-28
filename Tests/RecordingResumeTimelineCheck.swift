import AVFoundation
import Foundation

@main struct RecordingResumeTimelineCheck {
    static func block(_ id: UUID, start: Double) -> RecordingAudioBlock {
        RecordingAudioBlock(sourceID: id, start: start, sampleRate: 8000, channels: 1,
                            samples: Data(repeating: 0, count: 800 * MemoryLayout<Float>.size))
    }
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("resume-timeline-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = LocalMeetingRepository(root: root)
        let meeting = UUID(), revision = UUID(), mic = UUID(), app = UUID()
        try await repository.save(Meeting(id: meeting, title: "Resume", createdAt: .now, audioRevisionID: revision))
        let firstMic = RecordingChunkWriter(root: root, meetingID: meeting, revisionID: revision, sourceID: mic,
                                            sourceKind: "microphone", committer: repository)
        let firstApp = RecordingChunkWriter(root: root, meetingID: meeting, revisionID: revision, sourceID: app,
                                            sourceKind: "application", committer: repository)
        try await firstMic.append(block(mic, start: 0))
        try await firstApp.append(block(app, start: 0))
        try await firstMic.finish(at: 0.1)
        try await firstApp.finish(at: 0.12)
        // A long wall-clock pause contributes no active duration. The later
        // of the source ends is the start of the next segment.
        let resumed = RecordingHostTimeline(originNanoseconds: 100_000_000_000, activeOffset: 0.12)
        guard let start = resumed.seconds(atHostNanoseconds: 100_000_000_000),
              let end = resumed.seconds(atHostNanoseconds: 100_100_000_000) else { fatalError("Invalid timeline") }
        precondition(abs(start - 0.12) < 0.000001 && abs(end - 0.22) < 0.000001)
        let nextMic = RecordingChunkWriter(root: root, meetingID: meeting, revisionID: revision, sourceID: mic,
                                           sourceKind: "microphone", initialTime: 0.1, committer: repository)
        let nextApp = RecordingChunkWriter(root: root, meetingID: meeting, revisionID: revision, sourceID: app,
                                           sourceKind: "application", initialTime: 0.12, committer: repository)
        try await nextMic.append(block(mic, start: start))
        try await nextApp.append(block(app, start: start))
        try await nextMic.finish(at: end)
        try await nextApp.finish(at: end)
        let result = try await LocalMeetingRepository(root: root).list()[0]
        let micSource = result.audio.first { $0.id == mic }!, appSource = result.audio.first { $0.id == app }!
        precondition(micSource.chunks.count == 2 && appSource.chunks.count == 2)
        precondition(abs(micSource.chunks[1].originalRange.start - 0.12) < 0.000001)
        precondition(result.audioGaps!.contains { $0.sourceID == mic && abs($0.range.start - 0.1) < 0.000001 && abs($0.range.end - 0.12) < 0.000001 })
        precondition(!result.audioGaps!.contains { $0.range.end > 0.221 })
        print("Recording resume timeline checks passed")
    }
}
