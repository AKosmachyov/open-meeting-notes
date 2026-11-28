import AVFoundation
import Foundation

final class SidecarGate: @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    func block() { entered.signal(); release.wait() }
    func didEnter() -> Bool { entered.wait(timeout: .now()) == .success }
}
@main struct LiveStorageIsolationCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-live-isolation-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = UUID(), revision = UUID(), source = UUID()
        let repo = LocalMeetingRepository(root: root)
        try await repo.save(Meeting(id: meeting, title: "Fixture", createdAt: .now,
                                   audio: [.init(id: source, kind: "microphone", chunks: [])], audioRevisionID: revision))
        let gate = SidecarGate()
        let live = try LiveTranscriptSidecarStore(root: root, meetingID: meeting, revisionID: revision, sourceIDs: [source], beforeCommit: { gate.block() })
        let segment = TimedTranscriptSegment(id: UUID(), text: "fixture", originalRange: nil, language: nil, sourceID: source)
        let slowSave = Task.detached { try await live.appendLiveFinal(meetingID: meeting, revisionID: revision, segment: segment) }
        while !gate.didEnter() { await Task.yield() }
        let writer = RecordingChunkWriter(root: root, meetingID: meeting, revisionID: revision, sourceID: source, sourceKind: "microphone", committer: repo)
        let ingress = RecordingWriterIngress(writer: writer, sourceID: source, capacity: 32)
        let consumer = AudioConsumerHandoff(capacity: 1)
        let router = RecordingAudioRouter(writer: ingress, consumer: consumer)
        let samples: [Float] = (0..<800).map { index in
            let phase = Double(index) * 2.0 * Double.pi * 440.0 / 8000.0
            return Float(sin(phase) * 0.25)
        }
        let bytes = samples.withUnsafeBytes { Data($0) }
        var consumerDrops = 0
        for i in 0..<10 {
            let block = RecordingAudioBlock(sourceID: source, start: Double(i) / 10, sampleRate: 8_000, channels: 1, samples: bytes)
            let result = router.offer(block)
            guard result.writer == RecordingWriterIngress.Offer.accepted else { fatalError("audio writer dropped a fixture block") }
            if case .dropped = result.consumer { consumerDrops += 1 }
        }
        precondition(consumerDrops > 0)
        // Live storage is still blocked: audio must finish and commit anyway.
        try await ingress.finish(at: 1)
        let saved = try await repo.list()[0]
        guard let chunk = saved.audio.first?.chunks.first else { fatalError("audio chunk missing") }
        let audio = try AVAudioFile(forReading: root.appendingPathComponent("audio").appendingPathComponent(chunk.relativePath))
        precondition(audio.length == 8_000 && abs(chunk.originalRange.end - 1) < 0.0001)
        gate.release.signal()
        try await slowSave.value
        let liveResult = await live.snapshot()
        precondition(liveResult.segments == [segment])
        print("Blocked live storage did not interrupt durable audio")
    }
}
