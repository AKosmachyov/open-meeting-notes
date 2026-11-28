import AVFoundation
import Foundation

/// Accelerated storage exercise, not a real-time device capture benchmark.
@main struct RecordingEnduranceCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-endurance-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = LocalMeetingRepository(root: root)
        let meetingID = UUID(), revisionID = UUID(), mic = UUID(), app = UUID()
        let sources = [AudioSource(id: mic, kind: "microphone", chunks: []),
                       AudioSource(id: app, kind: "application", chunks: [])]
        try await repository.save(Meeting(id: meetingID, title: "Synthetic endurance", createdAt: .now,
                                          audio: sources, audioRevisionID: revisionID))
        let micWriter = RecordingChunkWriter(root: root, meetingID: meetingID, revisionID: revisionID,
            sourceID: mic, sourceKind: "microphone", committer: repository)
        let appWriter = RecordingChunkWriter(root: root, meetingID: meetingID, revisionID: revisionID,
            sourceID: app, sourceKind: "application", committer: repository)
        let samples = [Float](repeating: 0.125, count: 8_000)
        let bytes = samples.withUnsafeBytes { Data($0) }
        let duration = Int(ProcessInfo.processInfo.environment["OMN_ENDURANCE_SECONDS"] ?? "600") ?? 600
        precondition(duration > 0)
        let started = Date()
        for second in 0..<duration {
            // This accelerates minutes into milliseconds; let durable storage
            // catch up at each boundary rather than simulate an infinite input rate.
            if second > 0 && second % 60 == 0 {
                try await micWriter.waitForFinalization()
                try await appWriter.waitForFinalization()
            }
            for (source, writer) in [(mic, micWriter), (app, appWriter)] {
                try await writer.append(RecordingAudioBlock(sourceID: source, start: Double(second),
                    sampleRate: 8_000, channels: 1, samples: bytes))
            }
        }
        try await micWriter.finish(at: Double(duration))
        try await appWriter.finish(at: Double(duration))
        let restored = try await LocalMeetingRepository(root: root).list().first { $0.id == meetingID }!
        precondition(restored.audioGaps?.isEmpty != false)
        for source in restored.audio {
            precondition(source.chunks.count == (duration + 59) / 60)
            var frames: Int64 = 0
            var end = 0.0
            for chunk in source.chunks.sorted(by: { $0.originalRange.start < $1.originalRange.start }) {
                precondition(abs(chunk.originalRange.start - end) < 0.000001)
                end = chunk.originalRange.end
                let file = try AVAudioFile(forReading: root.appendingPathComponent("audio").appendingPathComponent(chunk.relativePath), commonFormat: .pcmFormatFloat32, interleaved: false)
                frames += file.length
                guard let sample = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1) else { fatalError("Could not allocate audio buffer") }
                for position in [AVAudioFramePosition(0), file.length - 1] {
                    file.framePosition = position
                    try file.read(into: sample, frameCount: 1)
                    precondition(sample.frameLength == 1 && abs(sample.floatChannelData![0][0] - 0.125) < 0.000001)
                }
            }
            precondition(end == Double(duration) && frames == Int64(duration * 8_000))
        }
        print("Accelerated two-source \(duration)-second recording storage check passed in \(Date().timeIntervalSince(started)) seconds")
    }
}
