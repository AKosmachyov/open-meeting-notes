import AVFoundation
import Foundation

actor SwitchCounter {
    var value: UInt64 = 0
    func next() -> UInt64 { value += 1; return value }
}
actor SwitchGate {
    private(set) var entered = false
    private var open = false
    private var continuations: [CheckedContinuation<Void, Never>] = []
    func wait() async { entered = true; if open { return }; await withCheckedContinuation { continuations.append($0) } }
    func release() { open = true; let pending = continuations; continuations = []; for continuation in pending { continuation.resume() } }
}
actor SwitchCompletion {
    private(set) var done = false
    func mark() { done = true }
}
actor SwitchSession: LiveTranscriptionSession {
    nonisolated let results: AsyncThrowingStream<TimedTranscriptSegment, any Error>
    let continuation: AsyncThrowingStream<TimedTranscriptSegment, any Error>.Continuation
    let label: String
    var source: UUID?
    init(label: String) {
        self.label = label
        let pair = AsyncThrowingStream<TimedTranscriptSegment, any Error>.makeStream()
        results = pair.stream; continuation = pair.continuation
    }
    func append(_ block: RecordingAudioBlock) {
        source = block.sourceID
        continuation.yield(.init(id: UUID(), text: label + " partial", originalRange: nil, language: nil, sourceID: source, isFinal: false))
    }
    func finish() {
        if let source { continuation.yield(.init(id: UUID(), text: label + " final", originalRange: nil, language: nil, sourceID: source)) }
        continuation.finish()
    }
    func cancel() {
        // Simulate a provider that sends an obsolete final result after cancel.
        if let source { continuation.yield(.init(id: UUID(), text: label + " stale", originalRange: nil, language: nil, sourceID: source)) }
        continuation.finish()
    }
}
actor SwitchEngine: LiveTranscribing {
    let label: String
    let gate: SwitchGate?
    let fail: Bool
    init(_ label: String, gate: SwitchGate? = nil, fail: Bool = false) { self.label = label; self.gate = gate; self.fail = fail }
    func capabilities() -> TranscriptionCapabilities { .init(modes: [.live], supportsDiarization: false, languages: .any, languageRestriction: .unsupported, worksOffline: true, checkpoint: .none, availability: .available) }
    func start(_ request: LiveTranscriptionRequest) async throws -> any LiveTranscriptionSession {
        if let gate { await gate.wait() }
        if fail { throw TranscriptionError.unavailable }
        return SwitchSession(label: label)
    }
}
actor RecoveringSwitchEngine: LiveTranscribing {
    private(set) var starts = 0
    func capabilities() -> TranscriptionCapabilities { .init(modes: [.live], supportsDiarization: false, languages: .any, languageRestriction: .unsupported, worksOffline: true, checkpoint: .none, availability: .available) }
    func start(_ request: LiveTranscriptionRequest) -> any LiveTranscriptionSession {
        starts += 1
        return RecoveringSwitchSession(fail: starts == 1)
    }
}
actor RecoveringSwitchSession: LiveTranscriptionSession {
    nonisolated let results: AsyncThrowingStream<TimedTranscriptSegment, any Error>
    let continuation: AsyncThrowingStream<TimedTranscriptSegment, any Error>.Continuation
    let fail: Bool
    init(fail: Bool) {
        self.fail = fail
        let pair = AsyncThrowingStream<TimedTranscriptSegment, any Error>.makeStream()
        results = pair.stream; continuation = pair.continuation
    }
    func append(_ block: RecordingAudioBlock) throws {
        if fail { throw TranscriptionError.interrupted }
        continuation.yield(.init(id: UUID(), text: "recovered", originalRange: nil, language: nil, sourceID: block.sourceID, isFinal: false))
    }
    func finish() { continuation.finish() }
    func cancel() { continuation.finish() }
}
struct SwitchFixtureSource: RecordingCaptureSource { func start() async throws {} ; func stop() async throws {} }
struct SwitchFixtureClock: RecordingMonotonicClock { nonisolated func nowNanoseconds() -> UInt64 { 2_000_000_001 } }
@main struct LiveModelSwitchRecordingCheck {
    static func eventually(_ condition: @escaping () async -> Bool, line: Int = #line) async throws {
        for _ in 0..<1000 { if await condition() { return }; try await Task.sleep(for: .milliseconds(5)) }
        fatalError("recording switch fixture timed out at line \(line)")
    }
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-switch-audio-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = UUID(), revision = UUID(), one = UUID(), two = UUID()
        let repository = LocalMeetingRepository(root: root)
        try await repository.save(Meeting(id: meeting, title: "Fixture", createdAt: .now,
            audio: [.init(id: one, kind: "microphone", chunks: []), .init(id: two, kind: "application", chunks: [])], audioRevisionID: revision))
        let store = try LiveTranscriptSidecarStore(root: root, meetingID: meeting, revisionID: revision, sourceIDs: [one, two])
        let slowGate = SwitchGate()
        let registry = LiveSessionRegistry(initialID: "a", initial: SwitchEngine("a"), resolve: { id in
            switch id {
            case "a": return SwitchEngine("a")
            case "b": return SwitchEngine("b")
            case "slow": return SwitchEngine("slow", gate: slowGate)
            default: throw TranscriptionError.unsupportedMode
            }
        }, loadOptions: { [] })
        let firstInput = AudioConsumerHandoff(capacity: 32), secondInput = AudioConsumerHandoff(capacity: 32)
        let request = LiveTranscriptionRequest(inputRevisionID: revision, options: .init(languageHints: [], requireLanguageRestriction: false))
        let first = LiveSourceSwitchboard(input: firstInput, store: store, meetingID: meeting, sourceID: one, request: request, startTime: 0, nextGeneration: { await registry.nextGeneration() })
        let second = LiveSourceSwitchboard(input: secondInput, store: store, meetingID: meeting, sourceID: two, request: request, startTime: 0, nextGeneration: { await registry.nextGeneration() })
        await registry.add([one: first, two: second])
        let firstWriter = RecordingChunkWriter(root: root, meetingID: meeting, revisionID: revision, sourceID: one, sourceKind: "microphone", committer: repository)
        let secondWriter = RecordingChunkWriter(root: root, meetingID: meeting, revisionID: revision, sourceID: two, sourceKind: "application", committer: repository)
        let firstIngress = RecordingWriterIngress(writer: firstWriter, sourceID: one, capacity: 64)
        let secondIngress = RecordingWriterIngress(writer: secondWriter, sourceID: two, capacity: 64)
        let firstRouter = RecordingAudioRouter(writer: firstIngress, consumer: firstInput)
        let secondRouter = RecordingAudioRouter(writer: secondIngress, consumer: secondInput)
        let timeline = RecordingHostTimeline(originNanoseconds: 1), clock = SwitchFixtureClock()
        let pipeline = RecordingPipeline(timeline: timeline, clock: clock,
            microphone: RecordingTrack(sourceID: one, source: SwitchFixtureSource(), ingress: firstIngress, consumer: firstInput),
            applicationAudio: RecordingTrack(sourceID: two, source: SwitchFixtureSource(), ingress: secondIngress, consumer: secondInput))
        let segment = SwitchableLiveRecordingSessionSegment(recording: PipelineRecordingSessionSegment(pipeline: pipeline, timeline: timeline, clock: clock), boards: [one: first, two: second], initial: SwitchEngine("a"))
        _ = try await segment.begin()
        try await eventually { let a = await first.snapshot(); let b = await second.snapshot(); return a.state == .active && b.state == .active }
        let samples: [Float] = (0..<800).map { Float(sin(Double($0) * Double.pi / 10) * 0.2) }
        let data = samples.withUnsafeBytes { Data($0) }
        func feed(_ i: Int) {
            for (id, router) in [(one, firstRouter), (two, secondRouter)] {
                let block = RecordingAudioBlock(sourceID: id, start: Double(i) / 10, sampleRate: 8_000, channels: 1, samples: data)
                guard router.offer(block).writer == .accepted else { fatalError("audio rejected") }
            }
        }
        feed(0)
        try await eventually { let a = await first.snapshot(); let b = await second.snapshot(); return a.hypothesis?.text == "a partial" && b.hypothesis?.text == "a partial" }
        do { try await registry.switchModel(to: "invalid"); fatalError("incompatible switch accepted") } catch TranscriptionError.unsupportedMode { }
        try await registry.switchModel(to: "slow")
        try await eventually { await slowGate.entered }
        for i in 1..<7 { feed(i) }
        try await registry.switchModel(to: "b")
        for i in 7..<13 { feed(i) }
        try await eventually { let a = await first.snapshot(); let b = await second.snapshot(); return a.hypothesis?.text == "b partial" && b.hypothesis?.text == "b partial" }
        try await registry.switchModel(to: "a")
        for i in 13..<20 { feed(i) }
        try await eventually { let a = await first.snapshot(); let b = await second.snapshot(); return a.hypothesis?.text == "a partial" && b.hypothesis?.text == "a partial" }
        _ = try await segment.finish()
        let completion = SwitchCompletion()
        let drain = Task { await registry.waitUntilFinished(); await completion.mark() }
        try await Task.sleep(for: .milliseconds(50))
        let finishedEarly = await completion.done
        precondition(!finishedEarly, "Registry drain must include retired model generations")
        await slowGate.release()
        await drain.value
        let finishedAfterRelease = await completion.done
        precondition(finishedAfterRelease, "Registry drain must complete after retired models finish")
        try await eventually { Set((await store.snapshot()).segments.filter { $0.text == "a final" }.compactMap(\.sourceID)).isSuperset(of: [one, two]) }
        let saved = try await repository.list()[0]
        for id in [one, two] {
            guard let chunk = saved.audio.first(where: { $0.id == id })?.chunks.first else { fatalError("missing audio") }
            let file = try AVAudioFile(forReading: root.appendingPathComponent("audio").appendingPathComponent(chunk.relativePath))
            precondition(file.length == 16_000)
        }
        let live = await store.snapshot()
        precondition(!live.segments.contains { $0.text.contains("stale") || $0.text.hasPrefix("slow") })
        precondition(live.gaps.contains { $0.sourceID == one } && live.gaps.contains { $0.sourceID == two })
        // A transient source failure must restart only its live consumer and
        // accept later audio; the missing interval remains visible for recovery.
        let recoveryInput = AudioConsumerHandoff(capacity: 32)
        let recoveryEngine = RecoveringSwitchEngine()
        let recoveryBoard = LiveSourceSwitchboard(input: recoveryInput, store: store, meetingID: meeting, sourceID: one, request: request, startTime: 2, nextGeneration: { await registry.nextGeneration() })
        await recoveryBoard.start(recoveryEngine)
        try await eventually { (await recoveryBoard.snapshot()).state == .active }
        _ = recoveryInput.offer(RecordingAudioBlock(sourceID: one, start: 2, sampleRate: 8_000, channels: 1, samples: data))
        try await eventually { let starts = await recoveryEngine.starts; let status = await recoveryBoard.snapshot(); return starts >= 2 && status.state == .active }
        _ = recoveryInput.offer(RecordingAudioBlock(sourceID: one, start: 2.1, sampleRate: 8_000, channels: 1, samples: data))
        try await eventually { (await recoveryBoard.snapshot()).hypothesis?.text == "recovered" }
        await recoveryBoard.end(at: 2.2)
        await recoveryBoard.waitUntilFinished()
        let recoveredRecord = await store.snapshot()
        precondition(recoveredRecord.gaps.contains { $0.sourceID == one && $0.range.end > 2 })
        print("Live switches and transient recovery preserved audio and fenced stale results")
    }
}
