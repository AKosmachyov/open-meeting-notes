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
@main struct LiveSourceSwitchboardCheck {
    static func eventually(_ condition: @escaping () async -> Bool) async throws {
        for _ in 0..<800 { if await condition() { return }; try await Task.sleep(for: .milliseconds(5)) }
        fatalError("switch fixture timed out")
    }
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-switch-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = UUID(), revision = UUID(), source = UUID(), counter = SwitchCounter()
        let store = try LiveTranscriptSidecarStore(root: root, meetingID: meeting, revisionID: revision, sourceIDs: [source])
        let input = AudioConsumerHandoff(capacity: 32)
        let request = LiveTranscriptionRequest(inputRevisionID: revision, options: .init(languageHints: [], requireLanguageRestriction: false))
        let board = LiveSourceSwitchboard(input: input, store: store, meetingID: meeting, sourceID: source, request: request, startTime: 0, nextGeneration: { await counter.next() })
        func block(_ start: Double) -> RecordingAudioBlock { .init(sourceID: source, start: start, sampleRate: 8_000, channels: 1, samples: Data(repeating: 0, count: 32_000)) }
        await board.start(SwitchEngine("old"))
        try await eventually { await board.snapshot().state == .active }
        _ = input.offer(block(0))
        try await eventually { await board.snapshot().hypothesis?.text == "old partial" }
        let gate = SwitchGate()
        _ = await board.replace(with: SwitchEngine("new", gate: gate))
        try await eventually { await gate.entered }
        _ = input.offer(block(1)); _ = input.offer(block(2))
        let loading = await board.snapshot()
        precondition(loading.state == .loading)
        await gate.release()
        try await eventually { await board.snapshot().hypothesis?.text == "new partial" }
        _ = await board.replace(with: SwitchEngine("failed", fail: true))
        try await eventually { await board.snapshot().state == .unavailable }
        _ = input.offer(block(3))
        _ = await board.replace(with: SwitchEngine("final"))
        try await eventually { await board.snapshot().state == .active }
        _ = input.offer(block(4))
        try await eventually { await board.snapshot().hypothesis?.text == "final partial" }
        input.finish(); await board.end(at: 5)
        try await eventually { (await store.snapshot()).segments.contains { $0.text == "final final" } }
        let record = await store.snapshot()
        precondition(!record.segments.contains { $0.text.contains("stale") })
        precondition(!record.gaps.isEmpty)
        print("Slow, failed and repeated live switches rejected stale results")
    }
}
