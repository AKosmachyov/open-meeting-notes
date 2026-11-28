import Foundation

nonisolated enum LiveTranscriptionState: Equatable, Sendable {
    case idle, loading, active, delayed, unavailable, failed, finished
}
nonisolated struct LiveTranscriptionSnapshot: Equatable, Sendable {
    let state: LiveTranscriptionState
    let hypothesis: TimedTranscriptSegment?
    let latestFinal: TimedTranscriptSegment?
    let gapCount: Int
    let persistenceFailed: Bool
}

/// Owns one source and one bounded consumer. Capture only offers blocks to the
/// handoff; this coordinator and all provider/storage work run independently.
actor LiveTranscriptionCoordinator {
    let handoff: AudioConsumerHandoff
    private let transcriber: any LiveTranscribing
    private let request: LiveTranscriptionRequest
    private let store: any LiveTranscriptStore
    private let meetingID: UUID
    private let sourceID: UUID
    private let startTime: Double
    private let generation: UInt64?
    private var retired = false
    private var currentSession: (any LiveTranscriptionSession)?
    private var state: LiveTranscriptionState = .idle
    private var hypothesis: TimedTranscriptSegment?
    private var latestFinal: TimedTranscriptSegment?
    private var gapCount = 0
    private var persistenceFailed = false
    private var lastSeen: Double
    private var receivedFirstBlock = false
    private var lastProcessed: Double
    private var failureFrom: Double?
    private var expectedEnd: Double?
    private var tailReported = false
    private var failureReported = false
    private var completed = false
    private var worker: Task<Void, Never>?

    init(handoff: AudioConsumerHandoff, transcriber: any LiveTranscribing,
         request: LiveTranscriptionRequest, store: any LiveTranscriptStore,
         meetingID: UUID, sourceID: UUID, startTime: Double, generation: UInt64? = nil) {
        precondition(startTime.isFinite && startTime >= 0)
        self.handoff = handoff; self.transcriber = transcriber; self.request = request
        self.store = store; self.meetingID = meetingID; self.sourceID = sourceID
        self.startTime = startTime; self.generation = generation; lastSeen = startTime; lastProcessed = startTime
    }
    func start() {
        guard state == .idle else { return }
        state = .loading
        worker = Task { await run() }
    }
    func snapshot() -> LiveTranscriptionSnapshot {
        let behind = handoff.latestOfferedEnd - lastProcessed > 2
        let visibleState: LiveTranscriptionState = state == .active && behind ? .delayed : state
        return LiveTranscriptionSnapshot(state: visibleState, hypothesis: hypothesis, latestFinal: latestFinal, gapCount: gapCount, persistenceFailed: persistenceFailed)
    }
    /// Only used during app termination; normal recording stop never waits on inference.
    func waitUntilFinished() async { await worker?.value }
    /// Must be called outside the recording stop critical path. A pending tail
    /// is conservatively marked as potentially needing recovery from audio.
    func end(at end: Double) async {
        guard end.isFinite, end >= startTime, expectedEnd == nil else { return }
        expectedEnd = end
        handoff.finish()
        if completed {
            if failureFrom != nil { await reportFailureIfNeeded() }
            else { await reportTailIfNeeded(from: lastSeen, reason: .dropped) }
        } else {
            // Give buffered input a short chance to drain without delaying stop.
            Task {
                try? await Task.sleep(for: .seconds(1))
                await self.reportPendingTail()
            }
        }
    }
    /// Retire an old engine without waiting for it to stop. Incomplete text is
    /// conservatively recoverable from the original audio for this generation.
    func retire(at end: Double) async {
        guard !retired else { return }
        retired = true; hypothesis = nil
        if failureFrom == nil { failureFrom = startTime }
        state = .delayed
        if let session = currentSession { Task { await session.cancel() } }
        await self.end(at: end)
    }
    private func reportPendingTail() async {
        guard !completed else { return }
        if state == .active || state == .loading { state = .delayed }
        if failureFrom != nil { await reportFailureIfNeeded() }
        else { await reportTailIfNeeded(from: lastProcessed, reason: .dropped) }
    }

    private func run() async {
        var session: (any LiveTranscriptionSession)?
        do {
            session = try await transcriber.start(request)
            if retired {
                // The worker is already downstream of recording. Await cleanup
                // so termination can safely wait for a late model load to end.
                if let session { await session.cancel() }
                session = nil
            } else {
                currentSession = session
                if state == .loading { state = .active }
            }
        } catch {
            if !retired { failureFrom = startTime; state = .unavailable }
        }
        var results: Task<Void, Never>?
        if let session {
            results = Task {
                do {
                    for try await segment in session.results { await self.receive(segment) }
                } catch is CancellationError { }
                catch { self.resultFailed() }
            }
        }
        var engine = session
        for await block in handoff.stream {
            if retired { lastSeen = max(lastSeen, block.end); continue }
            guard block.isValid, block.sourceID == sourceID, block.start >= lastSeen - 2 / block.sampleRate else {
                if failureFrom == nil { failureFrom = startTime; state = .failed }
                if let active = engine { await active.cancel(); engine = nil }
                continue
            }
            if block.start > lastSeen + 2 / block.sampleRate {
                await recordGap(start: lastSeen, end: block.start, reason: .dropped)
                // The capture clock is armed before devices start, and a new
                // generation can be installed between callbacks. A leading gap
                // is real coverage information, but cannot interrupt an engine
                // that has not received any audio yet.
                if receivedFirstBlock {
                    if failureFrom == nil { failureFrom = lastProcessed; state = .failed }
                    if let active = engine { await active.cancel(); engine = nil }
                }
            }
            receivedFirstBlock = true
            lastSeen = block.end
            if failureFrom != nil, let active = engine { await active.cancel(); engine = nil }
            if let active = engine {
                do { try await active.append(block); if !retired { lastProcessed = block.end } }
                catch {
                    if !retired {
                        if failureFrom == nil { failureFrom = startTime }
                        state = .failed
                    }
                    await active.cancel(); engine = nil
                }
            }
        }
        if retired, let active = engine { await active.cancel(); engine = nil }
        if let active = engine {
            do { try await active.finish() }
            catch {
                if failureFrom == nil { failureFrom = startTime }
                state = .failed
                await active.cancel()
            }
        }
        await results?.value
        completed = true
        currentSession = nil
        hypothesis = nil
        if failureFrom != nil { await reportFailureIfNeeded() }
        else { await reportTailIfNeeded(from: lastSeen, reason: .dropped) }
        if state == .active || state == .delayed || state == .loading { state = .finished }
        worker = nil
    }
    private func receive(_ segment: TimedTranscriptSegment) async {
        guard !retired else { return }
        guard segment.sourceID == sourceID else { resultFailed(); return }
        if segment.isFinal {
            do {
                if let generation, let fenced = store as? any GenerationAwareLiveTranscriptStore {
                    try await fenced.appendLiveFinal(meetingID: meetingID, revisionID: request.inputRevisionID, segment: segment, generation: generation)
                } else {
                    try await store.appendLiveFinal(meetingID: meetingID, revisionID: request.inputRevisionID, segment: segment)
                }
                guard !retired else { return }
                latestFinal = segment; hypothesis = nil
            } catch {
                guard !retired else { return }
                persistenceFailed = true; state = .failed; if failureFrom == nil { failureFrom = startTime }
            }
        } else { hypothesis = segment.text.isEmpty ? nil : segment }
    }
    private func resultFailed() {
        guard !retired else { return }
        if failureFrom == nil { failureFrom = startTime }
        if state != .unavailable { state = .failed }
    }
    private func reportFailureIfNeeded() async {
        guard !failureReported, let from = failureFrom, let end = expectedEnd, end > from else { return }
        failureReported = true
        await recordGap(start: from, end: end, reason: state == .unavailable ? .unavailable : .failed)
    }
    private func reportTailIfNeeded(from: Double, reason: LiveTranscriptGap.Reason) async {
        guard !tailReported, let end = expectedEnd, end > from else { return }
        tailReported = true
        await recordGap(start: from, end: end, reason: reason)
    }
    private func recordGap(start: Double, end: Double, reason: LiveTranscriptGap.Reason) async {
        guard start.isFinite, end.isFinite, start >= 0, end > start else { return }
        gapCount += 1
        let gap = LiveTranscriptGap(id: UUID(), sourceID: sourceID, range: .init(start: start, end: end), reason: reason)
        do { try await store.appendLiveGap(meetingID: meetingID, revisionID: request.inputRevisionID, gap: gap) }
        catch { persistenceFailed = true; state = .failed }
    }
}
