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
actor PartialFenceStore: GenerationAwareLiveTranscriptStore {
    var failingSource: UUID?
    var generations: [UUID: UInt64] = [:]
    func fail(_ id: UUID?) { failingSource = id }
    func setLiveGeneration(meetingID: UUID, revisionID: UUID, sourceID: UUID, generation: UInt64) throws {
        if sourceID == failingSource { throw TranscriptionError.failed }
        generations[sourceID] = generation
    }
    func appendLiveFinal(meetingID: UUID, revisionID: UUID, segment: TimedTranscriptSegment, generation: UInt64) throws {
        guard let source = segment.sourceID, generations[source] == generation else { throw TranscriptionError.failed }
    }
    func appendLiveFinal(meetingID: UUID, revisionID: UUID, segment: TimedTranscriptSegment) throws { throw TranscriptionError.failed }
    func appendLiveGap(meetingID: UUID, revisionID: UUID, gap: LiveTranscriptGap) throws { }
}
@main struct LiveRegistrySwitchFailureCheck {
    static func eventually(_ condition: @escaping () async -> Bool) async throws {
        for _ in 0..<600 { if await condition() { return }; try await Task.sleep(for: .milliseconds(5)) }
        fatalError("registry fixture timed out")
    }
    static func main() async throws {
        let store = PartialFenceStore(), meeting = UUID(), revision = UUID(), one = UUID(), two = UUID()
        let registry = LiveSessionRegistry(initialID: "a", initial: SwitchEngine("a"), resolve: { id in
            guard let id, ["a", "b"].contains(id) else { throw TranscriptionError.unsupportedMode }
            return SwitchEngine(id)
        }, loadOptions: { [] })
        let request = LiveTranscriptionRequest(inputRevisionID: revision, options: .init(languageHints: [], requireLanguageRestriction: false))
        let firstInput = AudioConsumerHandoff(capacity: 8), secondInput = AudioConsumerHandoff(capacity: 8)
        let first = LiveSourceSwitchboard(input: firstInput, store: store, meetingID: meeting, sourceID: one, request: request, startTime: 0, nextGeneration: { await registry.nextGeneration() })
        let second = LiveSourceSwitchboard(input: secondInput, store: store, meetingID: meeting, sourceID: two, request: request, startTime: 0, nextGeneration: { await registry.nextGeneration() })
        await registry.add([one: first, two: second]); await first.start(SwitchEngine("a")); await second.start(SwitchEngine("a"))
        try await eventually { let a = await first.snapshot(); let b = await second.snapshot(); return a.state == .active && b.state == .active }
        await store.fail(two)
        do { try await registry.switchModel(to: "b"); fatalError("partial failure hidden") } catch LiveSessionRegistry.SwitchError.partial { }
        let partial = await registry.snapshot()
        precondition(partial.partialSwitch && partial.selectedModelID == "b")
        let secondStatus = await second.snapshot()
        precondition(secondStatus.state == .unavailable)
        await store.fail(nil)
        try await registry.switchModel(to: "a")
        let recovered = await registry.snapshot()
        precondition(!recovered.partialSwitch && recovered.selectedModelID == "a")
        firstInput.finish(); secondInput.finish(); await first.end(at: 0); await second.end(at: 0)
        // A newer choice must win even when it immediately follows startup.
        for _ in 0..<25 {
            let source = UUID(), input = AudioConsumerHandoff(capacity: 4)
            let board = LiveSourceSwitchboard(input: input, store: store, meetingID: meeting, sourceID: source,
                request: request, startTime: 0, nextGeneration: { await registry.nextGeneration() })
            await board.start(SwitchEngine("initial"))
            guard await board.replace(with: SwitchEngine("newer")) else { fatalError("immediate switch failed") }
            _ = input.offer(RecordingAudioBlock(sourceID: source, start: 0, sampleRate: 8_000, channels: 1, samples: Data(repeating: 0, count: 32_000)))
            try await eventually { await board.snapshot().hypothesis?.text == "newer partial" }
            input.finish(); await board.end(at: 1)
        }
        print("Partial failures recover and immediate choices supersede startup")
    }
}
