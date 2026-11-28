import AVFoundation
import Foundation

/// End-to-end synthetic two-source fixture: two different rates and startup
/// offsets contain the same impulse at original time 0.75 seconds.
@main struct RecordingAlignmentCheck {
    static func makeBlock(source: UUID, start: Double, rate: Int, duration: Double) -> RecordingAudioBlock {
        let count = Int(Double(rate) * duration)
        let samples: [Float] = (0..<count).map { frame in
            let time = start + Double(frame) / Double(rate)
            return abs(time - 0.75) < 0.25 / Double(rate) ? 0.5 : 0
        }
        return RecordingAudioBlock(sourceID: source, start: start, sampleRate: Double(rate),
                                   channels: 1, samples: samples.withUnsafeBytes { Data($0) })
    }

    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("recording-alignment-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = LocalMeetingRepository(root: root)
        let meetingID = UUID(), revisionID = UUID(), microphone = UUID(), application = UUID()
        try await repository.save(Meeting(id: meetingID, title: "Synthetic alignment", createdAt: .now, audioRevisionID: revisionID))
        let micWriter = RecordingChunkWriter(root: root, meetingID: meetingID, revisionID: revisionID,
            sourceID: microphone, sourceKind: "microphone", maxChunkSeconds: 0.2, committer: repository)
        let appWriter = RecordingChunkWriter(root: root, meetingID: meetingID, revisionID: revisionID,
            sourceID: application, sourceKind: "application", maxChunkSeconds: 0.2, committer: repository)
        for index in 0..<8 {
            try await micWriter.append(makeBlock(source: microphone, start: 0.25 + Double(index) * 0.1, rate: 8000, duration: 0.1))
            try await appWriter.append(makeBlock(source: application, start: 0.35 + Double(index) * 0.1, rate: 16000, duration: 0.1))
        }
        try await micWriter.finish(at: 1.15)
        try await appWriter.finish(at: 1.15)
        let reopened = try await LocalMeetingRepository(root: root).list()[0]
        var impulses: [UUID: Double] = [:]
        for source in reopened.audio {
            for chunk in source.chunks {
                let path = root.appendingPathComponent("audio").appendingPathComponent(chunk.relativePath)
                let file = try AVAudioFile(forReading: path)
                let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
                try file.read(into: buffer)
                guard let samples = buffer.floatChannelData?[0] else { fatalError("Expected Float32") }
                for frame in 0..<Int(buffer.frameLength) where abs(samples[frame]) > 0.4 {
                    precondition(impulses[source.id] == nil, "Expected one impulse per source")
                    impulses[source.id] = chunk.originalRange.start + Double(frame) / buffer.format.sampleRate
                }
            }
        }
        guard let micTime = impulses[microphone], let appTime = impulses[application] else { fatalError("Missing impulse") }
        precondition(abs(micTime - 0.75) < 0.000125 && abs(appTime - 0.75) < 0.000125)
        precondition(abs(micTime - appTime) < 0.000125)
        let gaps = reopened.audioGaps ?? []
        precondition(gaps.contains { $0.sourceID == microphone && $0.range.start == 0 && $0.range.end == 0.25 })
        precondition(gaps.contains { $0.sourceID == application && $0.range.start == 0 && $0.range.end == 0.35 })
        print("Synthetic alignment checks passed: microphone=\(micTime), application=\(appTime)")
    }
}
