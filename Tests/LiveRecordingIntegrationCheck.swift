import AVFoundation
import Foundation

actor IntegrationGate {
    private(set) var entered = false
    private var open = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async { entered = true; if open { return }; await withCheckedContinuation { continuation = $0 } }
    func release() { open = true; continuation?.resume(); continuation = nil }
}
actor IntegrationCompletion {
    private(set) var done = false
    func mark() { done = true }
}
actor IntegrationSession: LiveTranscriptionSession {
    nonisolated let results: AsyncThrowingStream<TimedTranscriptSegment, any Error>
    private let continuation: AsyncThrowingStream<TimedTranscriptSegment, any Error>.Continuation
    private let gate: IntegrationGate
    private var last: RecordingAudioBlock?
    init(gate: IntegrationGate) {
        self.gate = gate
        let pair = AsyncThrowingStream<TimedTranscriptSegment, any Error>.makeStream()
        results = pair.stream; continuation = pair.continuation
    }
    func append(_ block: RecordingAudioBlock) async throws {
        await gate.wait()
        last = block
        continuation.yield(.init(id: UUID(), text: "synthetic partial", originalRange: nil, language: nil, sourceID: block.sourceID, isFinal: false))
    }
    func finish() {
        if let last { continuation.yield(.init(id: UUID(), text: "synthetic final", originalRange: .init(start: last.start, end: last.end), language: nil, sourceID: last.sourceID)) }
        continuation.finish()
    }
    func cancel() { continuation.finish(throwing: TranscriptionError.cancelled) }
}
actor IntegrationEngine: LiveTranscribing {
    let gate: IntegrationGate
    let fail: Bool
    init(gate: IntegrationGate, fail: Bool) { self.gate = gate; self.fail = fail }
    func capabilities() -> TranscriptionCapabilities { .init(modes: [.live], supportsDiarization: false, languages: .any, languageRestriction: .unsupported, worksOffline: true, checkpoint: .none, availability: .available) }
    func start(_ request: LiveTranscriptionRequest) throws -> any LiveTranscriptionSession {
        if fail { throw TranscriptionError.unavailable }
        return IntegrationSession(gate: gate)
    }
}
actor IntegrationSpeakerAnalyzer: LiveSpeakerAnalyzing {
    func available() async -> Bool { true }
    func analyze(_ blocks: [RecordingAudioBlock]) async throws -> [SpeakerTurn] {
        guard let first = blocks.first, let last = blocks.last else { return [] }
        return [SpeakerTurn(id: UUID(), sourceID: first.sourceID, speakerID: UUID(),
                            originalRange: .init(start: first.start, end: last.end))]
    }
}
struct IntegrationSource: RecordingCaptureSource { func start() async throws {} ; func stop() async throws {} }
struct IntegrationClock: RecordingMonotonicClock { nonisolated func nowNanoseconds() -> UInt64 { 1_000_000_001 } }
@main struct LiveRecordingIntegrationCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-live-recording-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = UUID(), revision = UUID(), first = UUID(), second = UUID()
        let repository = LocalMeetingRepository(root: root)
        try await repository.save(Meeting(id: meeting, title: "Fixture", createdAt: .now,
            audio: [.init(id: first, kind: "microphone", chunks: []), .init(id: second, kind: "application", chunks: [])], audioRevisionID: revision))
        let store = try LiveTranscriptSidecarStore(root: root, meetingID: meeting, revisionID: revision, sourceIDs: [first, second])
        let firstHandoff = AudioConsumerHandoff(capacity: 1), secondHandoff = AudioConsumerHandoff(capacity: 1)
        let gate = IntegrationGate(), request = LiveTranscriptionRequest(inputRevisionID: revision, options: .init(languageHints: [], requireLanguageRestriction: false))
        let firstLive = LiveTranscriptionCoordinator(handoff: firstHandoff, transcriber: IntegrationEngine(gate: gate, fail: false), request: request, store: store, meetingID: meeting, sourceID: first, startTime: 0)
        let secondLive = LiveTranscriptionCoordinator(handoff: secondHandoff, transcriber: IntegrationEngine(gate: gate, fail: true), request: request, store: store, meetingID: meeting, sourceID: second, startTime: 0)
        let firstWriter = RecordingChunkWriter(root: root, meetingID: meeting, revisionID: revision, sourceID: first, sourceKind: "microphone", committer: repository)
        let secondWriter = RecordingChunkWriter(root: root, meetingID: meeting, revisionID: revision, sourceID: second, sourceKind: "application", committer: repository)
        let firstIngress = RecordingWriterIngress(writer: firstWriter, sourceID: first, capacity: 32)
        let secondIngress = RecordingWriterIngress(writer: secondWriter, sourceID: second, capacity: 32)
        let speakerHandoff = AudioConsumerHandoff(capacity: 1)
        let firstRouter = RecordingAudioRouter(writer: firstIngress, consumer: firstHandoff, speakerConsumer: speakerHandoff)
        let secondRouter = RecordingAudioRouter(writer: secondIngress, consumer: secondHandoff)
        let timeline = RecordingHostTimeline(originNanoseconds: 1)
        let clock = IntegrationClock()
        let pipeline = RecordingPipeline(timeline: timeline, clock: clock,
            microphone: RecordingTrack(sourceID: first, source: IntegrationSource(), ingress: firstIngress, consumer: firstHandoff),
            applicationAudio: RecordingTrack(sourceID: second, source: IntegrationSource(), ingress: secondIngress, consumer: secondHandoff))
        let recording = PipelineRecordingSessionSegment(pipeline: pipeline, timeline: timeline, clock: clock)
        let segment = LiveRecordingSessionSegment(recording: recording, consumers: [first: firstLive, second: secondLive])
        _ = try await segment.begin()
        let samples: [Float] = (0..<800).map { Float(sin(Double($0) * Double.pi / 10) * 0.2) }
        let bytes = samples.withUnsafeBytes { Data($0) }
        func block(_ id: UUID, _ i: Int) -> RecordingAudioBlock { .init(sourceID: id, start: Double(i) / 10, sampleRate: 8_000, channels: 1, samples: bytes) }
        guard firstRouter.offer(block(first, 0)).writer == .accepted else { fatalError("writer rejected block") }
        for _ in 0..<400 { if await gate.entered { break }; try await Task.sleep(for: .milliseconds(5)) }
        let entered = await gate.entered
        precondition(entered)
        var dropped = false
        for i in 0..<10 {
            if i > 0 {
                let result = firstRouter.offer(block(first, i))
                guard result.writer == .accepted else { fatalError("first audio dropped") }
                if case .dropped = result.consumer { dropped = true }
            }
            guard secondRouter.offer(block(second, i)).writer == .accepted else { fatalError("second audio dropped") }
        }
        precondition(dropped)
        precondition(speakerHandoff.droppedCount > 0, "A stalled speaker consumer must not block the writer")
        var speakerIterator = speakerHandoff.stream.makeAsyncIterator()
        let speakerBlock = await speakerIterator.next()
        precondition(speakerBlock == block(first, 0), "Speaker analysis receives the same accepted capture audio")
        speakerHandoff.finish()
        let before = ContinuousClock.now
        let status = try await segment.finish()
        precondition(before.duration(to: .now) < .seconds(2) && status.values.allSatisfy { $0.outcome == .finished })
        let saved = try await repository.list()[0]
        for source in [first, second] {
            guard let chunk = saved.audio.first(where: { $0.id == source })?.chunks.first else { fatalError("missing source audio") }
            let file = try AVAudioFile(forReading: root.appendingPathComponent("audio").appendingPathComponent(chunk.relativePath))
            precondition(file.length == 8_000 && abs(chunk.originalRange.end - 1) < 0.0001)
        }
        for _ in 0..<400 {
            let gaps = await store.snapshot().gaps
            if gaps.contains(where: { $0.sourceID == first }) && gaps.contains(where: { $0.sourceID == second }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let record = await store.snapshot()
        if !(record.gaps.contains { $0.sourceID == first } && record.gaps.contains { $0.sourceID == second }) {
            let one = await firstLive.snapshot(), two = await secondLive.snapshot()
            let diagnostic = "Missing gaps: \(record.gaps.map { ($0.sourceID == first ? "first" : "second", $0.reason.rawValue) }); states: \(one.state), \(two.state), storage failures: \(one.persistenceFailed), \(two.persistenceFailed)\n"
            FileHandle.standardError.write(Data(diagnostic.utf8))
            fatalError("missing recoverable gap")
        }
        let completion = IntegrationCompletion()
        let draining = Task { await firstLive.waitUntilFinished(); await completion.mark() }
        try await Task.sleep(for: .milliseconds(50))
        let finishedEarly = await completion.done
        precondition(!finishedEarly, "Termination drain must wait for in-flight transcription")
        await gate.release()
        await draining.value
        let finishedAfterRelease = await completion.done
        precondition(finishedAfterRelease, "Termination drain must finish after the engine drains")
        // A successful live engine must publish text while the audio writer is
        // still open, then persist its final result independently at stop.
        let liveMeeting = UUID(), liveRevision = UUID(), liveSource = UUID(), otherSource = UUID()
        try await repository.save(Meeting(id: liveMeeting, title: "Live fixture", createdAt: .now,
            audio: [.init(id: liveSource, kind: "microphone", chunks: []), .init(id: otherSource, kind: "application", chunks: [])], audioRevisionID: liveRevision))
        let liveStore = try LiveTranscriptSidecarStore(root: root, meetingID: liveMeeting, revisionID: liveRevision, sourceIDs: [liveSource, otherSource])
        let liveHandoff = AudioConsumerHandoff(capacity: 32), openGate = IntegrationGate()
        await openGate.release()
        let liveRequest = LiveTranscriptionRequest(inputRevisionID: liveRevision, options: .init(languageHints: [], requireLanguageRestriction: false))
        let liveCoordinator = LiveTranscriptionCoordinator(handoff: liveHandoff, transcriber: IntegrationEngine(gate: openGate, fail: false), request: liveRequest, store: liveStore, meetingID: liveMeeting, sourceID: liveSource, startTime: 0)
        let liveWriter = RecordingChunkWriter(root: root, meetingID: liveMeeting, revisionID: liveRevision, sourceID: liveSource, sourceKind: "microphone", committer: repository)
        let otherWriter = RecordingChunkWriter(root: root, meetingID: liveMeeting, revisionID: liveRevision, sourceID: otherSource, sourceKind: "application", committer: repository)
        let liveIngress = RecordingWriterIngress(writer: liveWriter, sourceID: liveSource, capacity: 32)
        let otherIngress = RecordingWriterIngress(writer: otherWriter, sourceID: otherSource, capacity: 32)
        let speakerAnalyzer = IntegrationSpeakerAnalyzer()
        let liveSpeaker = LiveSpeakerCoordinator(sourceID: liveSource, analyzer: speakerAnalyzer, windowDuration: 0.1)
        let liveRouter = RecordingAudioRouter(writer: liveIngress, consumer: liveHandoff, speakerConsumer: liveSpeaker.input)
        let otherRouter = RecordingAudioRouter(writer: otherIngress, consumer: nil)
        let liveTimeline = RecordingHostTimeline(originNanoseconds: 1)
        let livePipeline = RecordingPipeline(timeline: liveTimeline, clock: clock,
            microphone: RecordingTrack(sourceID: liveSource, source: IntegrationSource(), ingress: liveIngress, consumer: liveHandoff),
            applicationAudio: RecordingTrack(sourceID: otherSource, source: IntegrationSource(), ingress: otherIngress))
        let speakerSegment = SpeakerRecordingSessionSegment(recording: PipelineRecordingSessionSegment(pipeline: livePipeline, timeline: liveTimeline, clock: clock), speakers: [liveSource: liveSpeaker], analyzer: speakerAnalyzer)
        let liveSegment = LiveRecordingSessionSegment(recording: speakerSegment, consumers: [liveSource: liveCoordinator])
        _ = try await liveSegment.begin()
        guard liveRouter.offer(block(liveSource, 0)).writer == .accepted else { fatalError("live audio rejected") }
        for _ in 0..<400 {
            if (await liveCoordinator.snapshot()).hypothesis?.text == "synthetic partial", !(await liveSpeaker.snapshot()).windows.isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let during = await liveCoordinator.snapshot()
        precondition(during.hypothesis?.text == "synthetic partial" && during.state == .active)
        let speakerDuring = await liveSpeaker.snapshot()
        precondition(speakerDuring.state == .active && speakerDuring.windows.first?.turns.count == 1, "Speaker analysis must run while transcription and recording are active")
        let statusDuring = await livePipeline.status()
        precondition(statusDuring[liveSource]?.outcome == .running, "The audio writer must remain active during both consumers")
        for i in 0..<10 {
            if i > 0 { guard liveRouter.offer(block(liveSource, i)).writer == .accepted else { fatalError("live audio dropped") } }
            guard otherRouter.offer(block(otherSource, i)).writer == .accepted else { fatalError("other audio dropped") }
        }
        _ = try await liveSegment.finish()
        for _ in 0..<400 { if !(await liveStore.snapshot()).segments.isEmpty { break }; try await Task.sleep(for: .milliseconds(5)) }
        let finalRecord = await liveStore.snapshot()
        precondition(finalRecord.segments.contains { $0.text == "synthetic final" && $0.isFinal })
        let savedLive = try await repository.list().first { $0.id == liveMeeting }!
        for source in [liveSource, otherSource] {
            guard let chunk = savedLive.audio.first(where: { $0.id == source })?.chunks.first else { fatalError("missing live fixture audio") }
            let file = try AVAudioFile(forReading: root.appendingPathComponent("audio").appendingPathComponent(chunk.relativePath))
            precondition(file.length == 8_000)
        }
        print("Concurrent live text, speaker detection, stalled/failed engines and two-source audio checks passed")
    }
}
