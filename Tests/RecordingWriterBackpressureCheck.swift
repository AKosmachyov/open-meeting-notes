import AVFoundation
import Foundation

// Hold the PCM writer itself to test exact queue budgets independently of
// scheduler speed. The gate is test-only; production has no blocking hook.
private final class WriterStall: Sendable {
    let entered = AsyncStream.makeStream(of: Bool.self)
    let release = DispatchSemaphore(value: 0)
}
extension RecordingChunkWriter {
    fileprivate func stallPCMForCheck(_ gate: WriterStall) {
        gate.entered.continuation.yield(true)
        gate.release.wait()
    }
}

private actor SlowRecordingCommitter: RecordingChunkCommitting {
    let repository: LocalMeetingRepository
    private var first = true
    init(_ repository: LocalMeetingRepository) { self.repository = repository }
    func prepareRecordingChunk(meetingID: UUID, revisionID: UUID, pending: PendingRecordingChunk) async throws {
        if first {
            first = false
            try await Task.sleep(for: .milliseconds(500))
        }
        try await repository.prepareRecordingChunk(meetingID: meetingID, revisionID: revisionID, pending: pending)
    }
    func appendRecordingChunk(meetingID: UUID, revisionID: UUID, sourceID: UUID,
                              sourceKind: String, chunk: AudioChunk, gaps: [AudioGap]) async throws {
        try await repository.appendRecordingChunk(meetingID: meetingID, revisionID: revisionID,
            sourceID: sourceID, sourceKind: sourceKind, chunk: chunk, gaps: gaps)
    }
    func appendRecordingGaps(meetingID: UUID, revisionID: UUID, sourceID: UUID,
                             sourceKind: String, gaps: [AudioGap]) async throws {
        try await repository.appendRecordingGaps(meetingID: meetingID, revisionID: revisionID,
            sourceID: sourceID, sourceKind: sourceKind, gaps: gaps)
    }
}

@main struct RecordingWriterBackpressureCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-backpressure-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = LocalMeetingRepository(root: root)
        let meeting = UUID(), revision = UUID()
        try await repository.save(Meeting(id: meeting, title: "Backpressure", createdAt: .now, audioRevisionID: revision))
        for channels: UInt32 in [1, 2] {
            let source = UUID()
            let writer = RecordingChunkWriter(root: root, meetingID: meeting, revisionID: revision,
                sourceID: source, sourceKind: channels == 1 ? "microphone" : "application", committer: repository)
            let ingress = RecordingWriterIngress(writer: writer, sourceID: source)
            let stall = WriterStall()
            let stalled = Task { await writer.stallPCMForCheck(stall) }
            for await _ in stall.entered.stream { break }
            let frames = 512, rate = 48_000.0
            let samples = [Float](repeating: 0.125, count: frames * Int(channels)).withUnsafeBytes { Data($0) }
            var accepted = 0
            // Replay callbacks much faster than real time. This exercises both
            // the 30-second bound and exact frame accounting after overload.
            for index in 0..<6_000 {
                let block = RecordingAudioBlock(sourceID: source, start: Double(index * frames) / rate,
                    sampleRate: rate, channels: channels, samples: samples)
                switch ingress.offer(block) {
                case .accepted: accepted += 1
                case .dropped: break
                default: fatalError("Unexpected writer shutdown")
                }
            }
            let peak = ingress.diagnostics()
            precondition(peak.peakBufferedSeconds <= 30.000001 && peak.peakBufferedBytes <= 32 * 1024 * 1024)
            precondition(peak.peakBufferedSeconds > 29.9, "Recording still uses a short block-count buffer")
            stall.release.signal()
            await stalled.value
            try await ingress.finish(at: 64)
            let saved = try await repository.list()[0]
            let chunks = saved.audio.first { $0.id == source }!.chunks
            var savedFrames: Int64 = 0
            for chunk in chunks {
                let file = try AVAudioFile(forReading: root.appendingPathComponent("audio").appendingPathComponent(chunk.relativePath))
                savedFrames += file.length
            }
            precondition(savedFrames == Int64(accepted * frames), "Accepted audio was lost while finalizing")
            if peak.droppedBlocks > 0 {
                precondition(saved.audioGaps?.contains { $0.sourceID == source && $0.reason == .writerOverload } == true)
            }
            precondition(writer.diagnostics().pendingChunks == 0)
            print("\(channels)-channel burst: peak \(peak.peakBufferedSeconds)s, \(peak.peakBufferedBytes) bytes; all \(accepted) accepted blocks saved")
        }
        // At high sample rates/channel counts the byte limit must win before
        // the duration limit. Use real supported PCM dimensions, not a tiny cap.
        let byteSource = UUID()
        let byteWriter = RecordingChunkWriter(root: root, meetingID: meeting, revisionID: revision,
            sourceID: byteSource, sourceKind: "application", committer: repository)
        let byteIngress = RecordingWriterIngress(writer: byteWriter, sourceID: byteSource)
        let byteStall = WriterStall()
        let byteStalled = Task { await byteWriter.stallPCMForCheck(byteStall) }
        for await _ in byteStall.entered.stream { break }
        let largeSamples = Data(count: 48_000 * 8 * MemoryLayout<Float>.size)
        var byteAccepted = 0
        for index in 0..<64 {
            let block = RecordingAudioBlock(sourceID: byteSource, start: Double(index) / 4,
                sampleRate: 192_000, channels: 8, samples: largeSamples)
            if byteIngress.offer(block) == .accepted { byteAccepted += 1 }
        }
        let bytePeak = byteIngress.diagnostics()
        precondition(bytePeak.peakBufferedBytes > 30 * 1024 * 1024 && bytePeak.peakBufferedBytes <= 32 * 1024 * 1024)
        precondition(bytePeak.peakBufferedSeconds < 30 && bytePeak.droppedBlocks > 0)
        byteStall.release.signal()
        await byteStalled.value
        try await byteIngress.finish(at: 16)
        let byteSaved = try await repository.list()[0].audio.first { $0.id == byteSource }!.chunks
        var byteFrames: Int64 = 0
        for chunk in byteSaved {
            byteFrames += try AVAudioFile(forReading: root.appendingPathComponent("audio").appendingPathComponent(chunk.relativePath)).length
        }
        precondition(byteFrames == Int64(byteAccepted * 48_000))
        print("32 MiB aggregate buffer limit checks passed")
        // Two sources, a 500 ms metadata stall (longer than the former queue),
        // and one deliberate input gap must retain every delivered frame.
        let sources = [UUID(), UUID()]
        let writers = sources.enumerated().map { index, source in
            RecordingChunkWriter(root: root, meetingID: meeting, revisionID: revision,
                sourceID: source, sourceKind: index == 0 ? "microphone" : "application",
                maxChunkSeconds: 2, committer: SlowRecordingCommitter(repository))
        }
        let ingresses = sources.enumerated().map { index, source in
            RecordingWriterIngress(writer: writers[index], sourceID: source)
        }
        for index in 0..<512 {
            for track in 0..<2 {
                let block = RecordingAudioBlock(sourceID: sources[track],
                    start: Double(index * 512) / 48_000 + (index >= 256 ? 0.25 : 0),
                    sampleRate: 48_000, channels: UInt32(track + 1),
                    samples: Data(count: 512 * (track + 1) * MemoryLayout<Float>.size))
                precondition(ingresses[track].offer(block) == .accepted)
            }
        }
        let end = Double(512 * 512) / 48_000 + 0.25
        async let micFinished: Void = ingresses[0].finish(at: end)
        async let appFinished: Void = ingresses[1].finish(at: end)
        _ = try await (micFinished, appFinished)
        let saved = try await repository.list()[0]
        for track in 0..<2 {
            let chunks = saved.audio.first { $0.id == sources[track] }!.chunks
            var frames: Int64 = 0
            for chunk in chunks {
                frames += try AVAudioFile(forReading: root.appendingPathComponent("audio").appendingPathComponent(chunk.relativePath)).length
            }
            precondition(frames == 512 * 512)
            let gaps = saved.audioGaps!.filter { $0.sourceID == sources[track] }
            precondition(gaps.count == 1 && gaps[0].reason == .missingInput)
            precondition(abs(gaps[0].range.end - gaps[0].range.start - 0.25) < 0.000001)
            precondition(ingresses[track].diagnostics().droppedBlocks == 0)
            precondition(writers[track].diagnostics().maxCommitSeconds >= 0.45)
        }
        print("Two-source slow-commit and isolated-gap checks passed")
        // Oversized blocks must be rejected even when the queue is empty.
        for (seconds, bytes) in [(1.0, 32 * 1024 * 1024), (30.0, 1024)] {
            let source = UUID()
            let writer = RecordingChunkWriter(root: root, meetingID: meeting, revisionID: revision,
                sourceID: source, sourceKind: "microphone", committer: repository)
            let ingress = RecordingWriterIngress(writer: writer, sourceID: source,
                maxBufferedSeconds: seconds, maxBufferedBytes: bytes)
            let block = RecordingAudioBlock(sourceID: source, start: 0, sampleRate: 48_000, channels: 1,
                samples: Data(count: 96_000 * MemoryLayout<Float>.size))
            if case .dropped = ingress.offer(block) {} else { fatalError("Buffer budget exceeded") }
            try await ingress.finish(at: 2)
            let saved = try await repository.list()[0]
            precondition(saved.audioGaps?.contains { $0.sourceID == source && $0.reason == .writerOverload && $0.range == AudioRange(start: 0, end: 2) } == true)
        }
        print("Recording writer backpressure checks passed")
    }
}
