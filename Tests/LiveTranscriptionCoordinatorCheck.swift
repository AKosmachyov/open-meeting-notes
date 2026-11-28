import Foundation

actor LiveFixtureStore: LiveTranscriptStore {
    var segments: [TimedTranscriptSegment] = []
    var gaps: [LiveTranscriptGap] = []
    func appendLiveFinal(meetingID: UUID, revisionID: UUID, segment: TimedTranscriptSegment) { segments.append(segment) }
    func appendLiveGap(meetingID: UUID, revisionID: UUID, gap: LiveTranscriptGap) { gaps.append(gap) }
    func snapshot() -> ([TimedTranscriptSegment], [LiveTranscriptGap]) { (segments, gaps) }
}
actor LiveFixtureGate {
    var entered = false
    var open = false
    var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        entered = true
        if open { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { open = true; continuation?.resume(); continuation = nil }
}
actor LiveFixtureSession: LiveTranscriptionSession {
    nonisolated let results: AsyncThrowingStream<TimedTranscriptSegment, any Error>
    let continuation: AsyncThrowingStream<TimedTranscriptSegment, any Error>.Continuation
    let sourceID: UUID
    let gate: LiveFixtureGate?
    var last: RecordingAudioBlock?
    init(sourceID: UUID, gate: LiveFixtureGate?) {
        self.sourceID = sourceID; self.gate = gate
        let pair = AsyncThrowingStream<TimedTranscriptSegment, any Error>.makeStream()
        results = pair.stream; continuation = pair.continuation
    }
    func append(_ block: RecordingAudioBlock) async throws {
        if let gate { await gate.wait() }
        last = block
        continuation.yield(.init(id: UUID(), text: "partial", originalRange: nil, language: nil, sourceID: sourceID, isFinal: false))
    }
    func finish() {
        if let last { continuation.yield(.init(id: UUID(), text: "final", originalRange: .init(start: last.start, end: last.end), language: nil, sourceID: sourceID)) }
        continuation.finish()
    }
    func cancel() { continuation.finish(throwing: TranscriptionError.cancelled) }
}
actor LivePrefixFixtureSession: LiveTranscriptionSession {
    nonisolated let results: AsyncThrowingStream<TimedTranscriptSegment, any Error>
    private let continuation: AsyncThrowingStream<TimedTranscriptSegment, any Error>.Continuation
    private let sourceID: UUID
    private var text = LiveTranscriptText()

    init(sourceID: UUID) {
        self.sourceID = sourceID
        (results, continuation) = AsyncThrowingStream.makeStream()
    }

    func append(_ block: RecordingAudioBlock) {
        if block.start == 0 {
            publish(committed: "Первый при", tentative: "мер.", finished: false)
        } else {
            publish(committed: "Первый пример. Второй ", tentative: "", finished: false)
        }
    }

    func finish() {
        publish(committed: "Первый пример. Второй готов.", tentative: "", finished: true)
        continuation.finish()
    }

    func cancel() { continuation.finish(throwing: TranscriptionError.cancelled) }

    private func publish(committed: String, tentative: String, finished: Bool) {
        let update = text.consume(committed: committed, tentative: tentative, finished: finished)
        if !update.saved.isEmpty {
            continuation.yield(.init(id: UUID(), text: update.saved, originalRange: nil, language: nil, sourceID: sourceID))
        }
        if !finished {
            continuation.yield(.init(id: UUID(), text: update.preview, originalRange: nil, language: nil, sourceID: sourceID, isFinal: false))
        }
    }
}
actor LiveFixtureEngine: LiveTranscribing {
    let sourceID: UUID
    let gate: LiveFixtureGate?
    let startupGate: LiveFixtureGate?
    let shouldFail: Bool
    let incremental: Bool
    init(sourceID: UUID, gate: LiveFixtureGate? = nil, startupGate: LiveFixtureGate? = nil, shouldFail: Bool = false, incremental: Bool = false) {
        self.sourceID = sourceID
        self.gate = gate
        self.startupGate = startupGate
        self.shouldFail = shouldFail
        self.incremental = incremental
    }
    func capabilities() -> TranscriptionCapabilities { .init(modes: [.live], supportsDiarization: false, languages: .any, languageRestriction: .unsupported, worksOffline: true, checkpoint: .none, availability: .available) }
    func start(_ request: LiveTranscriptionRequest) async throws -> any LiveTranscriptionSession {
        if let startupGate { await startupGate.wait() }
        if shouldFail { throw TranscriptionError.unavailable }
        if incremental { return LivePrefixFixtureSession(sourceID: sourceID) }
        return LiveFixtureSession(sourceID: sourceID, gate: gate)
    }
}
@main struct LiveTranscriptionCoordinatorCheck {
    static func eventually(_ condition: @escaping () async -> Bool) async throws {
        for _ in 0..<400 { if await condition() { return }; try await Task.sleep(for: .milliseconds(5)) }
        fatalError("fixture timed out")
    }
    static func main() async throws {
        let source = UUID(), meeting = UUID(), revision = UUID()
        let request = LiveTranscriptionRequest(inputRevisionID: revision, options: .init(languageHints: [], requireLanguageRestriction: false))
        func block(_ start: Double) -> RecordingAudioBlock {
            .init(sourceID: source, start: start, sampleRate: 8_000, channels: 1, samples: Data(repeating: 0, count: 32_000))
        }
        let store = LiveFixtureStore(), handoff = AudioConsumerHandoff(capacity: 2)
        let coordinator = LiveTranscriptionCoordinator(handoff: handoff, transcriber: LiveFixtureEngine(sourceID: source), request: request, store: store, meetingID: meeting, sourceID: source, startTime: 0)
        await coordinator.start()
        _ = handoff.offer(block(0))
        await coordinator.end(at: 1)
        try await eventually { await coordinator.snapshot().state == .finished }
        let saved = await store.snapshot()
        precondition(saved.0.count == 1 && saved.0[0].isFinal && saved.1.isEmpty)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        func openSidecar(create: Bool) throws -> LiveTranscriptSidecarStore {
            try .init(root: root, meetingID: meeting, revisionID: revision, sourceIDs: [source], create: create)
        }
        let prefixStore = try openSidecar(create: true)
        let prefixHandoff = AudioConsumerHandoff(capacity: 2)
        let prefix = LiveTranscriptionCoordinator(handoff: prefixHandoff,
            transcriber: LiveFixtureEngine(sourceID: source, incremental: true), request: request,
            store: prefixStore, meetingID: meeting, sourceID: source, startTime: 0)
        await prefix.start()
        _ = prefixHandoff.offer(block(0))
        try await eventually { await prefix.snapshot().hypothesis?.text == "пример." }
        let firstCommit = await (try openSidecar(create: false)).snapshot()
        precondition(firstCommit.segments.map(\.text) == ["Первый"])
        _ = prefixHandoff.offer(block(1))
        try await eventually {
            let status = await prefix.snapshot()
            return status.latestFinal?.text == "пример. Второй" && status.hypothesis == nil
        }
        let secondCommit = await (try openSidecar(create: false)).snapshot()
        precondition(secondCommit.segments.map(\.text) == ["Первый", "пример. Второй"])
        await prefix.end(at: 2)
        await prefix.waitUntilFinished()
        let finalCommit = await (try openSidecar(create: false)).snapshot()
        precondition(finalCommit.segments.map(\.text) == ["Первый", "пример. Второй", "готов."])
        precondition(Set(finalCommit.segments.map(\.id)).count == 3)
        var unspacedText = LiveTranscriptText()
        let japanese = unspacedText.consume(committed: "一つ目です。次", tentative: "です", finished: false)
        precondition(japanese.saved == "一つ目です。" && japanese.preview == "次です")
        let longSentence = String(repeating: "次", count: 130)
        let unbroken = unspacedText.consume(committed: japanese.saved + longSentence, tentative: "", finished: false)
        precondition(unbroken.saved.count == 129 && unbroken.preview == "次")

        // Hardware capture and a replacement engine can begin after the
        // generation boundary. No audio has reached the recognizer yet, so
        // this leading gap must not cancel an otherwise usable session.
        for offset in [0.0, 12.0] {
            let startupStore = LiveFixtureStore(), startupHandoff = AudioConsumerHandoff(capacity: 2)
            let startup = LiveTranscriptionCoordinator(handoff: startupHandoff, transcriber: LiveFixtureEngine(sourceID: source), request: request, store: startupStore, meetingID: meeting, sourceID: source, startTime: offset)
            await startup.start()
            _ = startupHandoff.offer(block(offset + 0.125))
            await startup.end(at: offset + 1.125)
            await startup.waitUntilFinished()
            let startupSaved = await startupStore.snapshot()
            precondition(startupSaved.0.count == 1, "initial capture latency cancelled live transcription")
            precondition(startupSaved.1.count == 1 && startupSaved.1[0].range == AudioRange(start: offset, end: offset + 0.125))
        }
        let loadingGate = LiveFixtureGate(), loadingStore = LiveFixtureStore()
        let loadingHandoff = AudioConsumerHandoff(capacity: 2, keepNewest: true)
        let loading = LiveTranscriptionCoordinator(handoff: loadingHandoff,
            transcriber: LiveFixtureEngine(sourceID: source, startupGate: loadingGate),
            request: request, store: loadingStore, meetingID: meeting, sourceID: source, startTime: 0)
        await loading.start()
        try await eventually { await loadingGate.entered }
        for i in 0..<4 { _ = loadingHandoff.offer(block(Double(i))) }
        await loadingGate.release()
        try await eventually {
            let status = await loading.snapshot()
            return status.hypothesis != nil && status.state == .active
        }
        _ = loadingHandoff.offer(block(4))
        await loading.end(at: 5)
        await loading.waitUntilFinished()
        let loadingSaved = await loadingStore.snapshot()
        precondition(loadingSaved.0.first?.originalRange == AudioRange(start: 4, end: 5),
            "A full startup queue must let the recognizer continue into current audio")
        precondition(loadingSaved.1.map(\.range) == [AudioRange(start: 0, end: 2)],
            "Only the skipped startup audio should need recovery")
        // A gap after audio was consumed still interrupts the stream.
        let gapStore = LiveFixtureStore(), gapHandoff = AudioConsumerHandoff(capacity: 2)
        let interrupted = LiveTranscriptionCoordinator(handoff: gapHandoff, transcriber: LiveFixtureEngine(sourceID: source), request: request, store: gapStore, meetingID: meeting, sourceID: source, startTime: 0)
        await interrupted.start()
        _ = gapHandoff.offer(block(0))
        try await eventually { await interrupted.snapshot().hypothesis != nil }
        _ = gapHandoff.offer(block(1.125))
        await interrupted.end(at: 2.125)
        await interrupted.waitUntilFinished()
        let interruptedStatus = await interrupted.snapshot()
        precondition(interruptedStatus.state == .failed)
        let failedStore = LiveFixtureStore(), failedHandoff = AudioConsumerHandoff(capacity: 2)
        let failed = LiveTranscriptionCoordinator(handoff: failedHandoff, transcriber: LiveFixtureEngine(sourceID: source, shouldFail: true), request: request, store: failedStore, meetingID: meeting, sourceID: source, startTime: 0)
        await failed.start(); _ = failedHandoff.offer(block(0)); await failed.end(at: 1)
        try await eventually { !(await failedStore.snapshot().1).isEmpty }
        let failedGap = await failedStore.snapshot().1[0]
        precondition(failedGap.range == AudioRange(start: 0, end: 1) && failedGap.reason == .unavailable)
        let gate = LiveFixtureGate(), slowStore = LiveFixtureStore(), slowHandoff = AudioConsumerHandoff(capacity: 1)
        let slow = LiveTranscriptionCoordinator(handoff: slowHandoff, transcriber: LiveFixtureEngine(sourceID: source, gate: gate), request: request, store: slowStore, meetingID: meeting, sourceID: source, startTime: 0)
        await slow.start(); _ = slowHandoff.offer(block(0))
        try await eventually { await gate.entered }
        precondition(slowHandoff.offer(block(1)) == .accepted)
        guard case .dropped = slowHandoff.offer(block(2)) else { fatalError("bounded queue did not drop") }
        let delayed = await slow.snapshot()
        precondition(delayed.state == .delayed)
        let start = ContinuousClock.now
        await slow.end(at: 3)
        precondition(start.duration(to: .now) < .milliseconds(300))
        try await eventually { !(await slowStore.snapshot().1).isEmpty }
        let stalledGap = await slowStore.snapshot().1[0]
        precondition(stalledGap.range.start == 0 && stalledGap.range.end == 3)
        await gate.release()
        print("Live coordinator checks passed")
    }
}
