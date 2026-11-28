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
@main struct LivePauseResumeSwitchCheck {
    static func eventually(_ condition: @escaping () async -> Bool) async throws {
        for _ in 0..<800 { if await condition() { return }; try await Task.sleep(for: .milliseconds(5)) }
        fatalError("pause/resume fixture timed out")
    }
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-switch-resume-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = UUID(), revision = UUID(), source = UUID()
        let store = try LiveTranscriptSidecarStore(root: root, meetingID: meeting, revisionID: revision, sourceIDs: [source])
        let registry = LiveSessionRegistry(initialID: "a", initial: SwitchEngine("a"), resolve: { id in
            guard let id, ["a", "b"].contains(id) else { throw TranscriptionError.unsupportedMode }
            return SwitchEngine(id)
        }, loadOptions: { [] })
        let request = LiveTranscriptionRequest(inputRevisionID: revision, options: .init(languageHints: [], requireLanguageRestriction: false))
        func block(_ time: Double) -> RecordingAudioBlock { .init(sourceID: source, start: time, sampleRate: 8_000, channels: 1, samples: Data(repeating: 0, count: 32_000)) }
        let firstInput = AudioConsumerHandoff(capacity: 8)
        let first = LiveSourceSwitchboard(input: firstInput, store: store, meetingID: meeting, sourceID: source,
            request: request, startTime: 0, nextGeneration: { await registry.nextGeneration() })
        await registry.add([source: first]); await first.start(SwitchEngine("a"))
        try await eventually { await first.snapshot().state == .active }
        _ = firstInput.offer(block(0))
        try await eventually { await first.snapshot().hypothesis?.text == "a partial" }
        try await registry.switchModel(to: "b")
        _ = firstInput.offer(block(1))
        try await eventually { await first.snapshot().hypothesis?.text == "b partial" }
        firstInput.finish(); await first.end(at: 2)
        try await eventually { (await store.snapshot()).segments.contains { $0.text == "b final" } }
        let secondInput = AudioConsumerHandoff(capacity: 8)
        let second = LiveSourceSwitchboard(input: secondInput, store: store, meetingID: meeting, sourceID: source,
            request: request, startTime: 2, nextGeneration: { await registry.nextGeneration() })
        await registry.add([source: second])
        let selected = await registry.currentEngine(fallback: SwitchEngine("unexpected"))
        await second.start(selected)
        try await eventually { await second.snapshot().state == .active }
        let stale = TimedTranscriptSegment(id: UUID(), text: "stale after resume", originalRange: nil, language: nil, sourceID: source)
        do { try await store.appendLiveFinal(meetingID: meeting, revisionID: revision, segment: stale, generation: 2); fatalError("old generation accepted") } catch LiveTranscriptSidecarStore.StoreError.staleGeneration { }
        _ = secondInput.offer(block(2))
        try await eventually { await second.snapshot().hypothesis?.text == "b partial" }
        secondInput.finish(); await second.end(at: 3)
        try await eventually { (await store.snapshot()).segments.filter { $0.text == "b final" }.count == 2 }
        let saved = await store.snapshot()
        precondition(!saved.segments.contains { $0.text == "stale after resume" })
        print("Selected live model and generation fencing survive pause/resume")
    }
}
