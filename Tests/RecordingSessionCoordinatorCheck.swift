import Foundation

private enum TestError: Error { case expected }
private func status(_ outcome: RecordingTrackOutcome, _ end: Double?, writerFailed: Bool = false) -> RecordingTrackStatus {
    RecordingTrackStatus(outcome: outcome, diagnostics: RecordingCaptureDiagnostics(), writerFailed: writerFailed, end: end)
}
private actor FakeSegment: RecordingSessionSegment {
    let started: [UUID: RecordingTrackOutcome]
    private var results: [[UUID: RecordingTrackStatus]]
    private var time: Double
    private var heldBegin = false
    private var failBegin = false
    private var beginEntered = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var gate: CheckedContinuation<Void, Never>?
    private(set) var beginCount = 0
    private(set) var finishCount = 0
    init(started: [UUID: RecordingTrackOutcome], results: [[UUID: RecordingTrackStatus]], time: Double, heldBegin: Bool = false, failBegin: Bool = false) {
        self.started = started; self.results = results; self.time = time; self.heldBegin = heldBegin; self.failBegin = failBegin
    }
    func begin() async throws -> [UUID: RecordingTrackOutcome] {
        beginCount += 1
        if heldBegin {
            beginEntered = true; waiter?.resume(); waiter = nil
            await withCheckedContinuation { gate = $0 }
        }
        if failBegin { throw TestError.expected }
        return started
    }
    func finish() async throws -> [UUID: RecordingTrackStatus] {
        finishCount += 1
        guard !results.isEmpty else { throw TestError.expected }
        return results.removeFirst()
    }
    func currentActiveTime() async -> Double? { time }
    func waitUntilBeginning() async { if beginEntered { return }; await withCheckedContinuation { waiter = $0 } }
    func release() { gate?.resume(); gate = nil }
    func counts() -> (Int, Int) { (beginCount, finishCount) }
}
private actor HeldFinishSegment: RecordingSessionSegment {
    let started: [UUID: RecordingTrackOutcome]
    let result: [UUID: RecordingTrackStatus]
    private var entered = false
    private var waiting: CheckedContinuation<Void, Never>?
    private var gate: CheckedContinuation<Void, Never>?
    private(set) var finishCount = 0
    init(started: [UUID: RecordingTrackOutcome], result: [UUID: RecordingTrackStatus]) {
        self.started = started; self.result = result
    }
    func begin() async throws -> [UUID: RecordingTrackOutcome] { started }
    func finish() async throws -> [UUID: RecordingTrackStatus] {
        finishCount += 1; entered = true; waiting?.resume(); waiting = nil
        await withCheckedContinuation { gate = $0 }
        return result
    }
    func currentActiveTime() async -> Double? { 1 }
    func waitUntilFinishing() async { if entered { return }; await withCheckedContinuation { waiting = $0 } }
    func release() { gate?.resume(); gate = nil }
}
private struct HeldFinishFactory: RecordingSessionSegmentFactory {
    let segment: HeldFinishSegment
    func makeSegment(activeOffset: Double, previousEnds: [UUID: Double]) async throws -> any RecordingSessionSegment { segment }
}
private actor FakeFactory: RecordingSessionSegmentFactory {
    var segments: [FakeSegment]
    var requests: [(Double, [UUID: Double])] = []
    init(_ segments: [FakeSegment]) { self.segments = segments }
    func makeSegment(activeOffset: Double, previousEnds: [UUID: Double]) async throws -> any RecordingSessionSegment {
        requests.append((activeOffset, previousEnds))
        guard !segments.isEmpty else { throw TestError.expected }
        return segments.removeFirst()
    }
    func values() -> [(Double, [UUID: Double])] { requests }
}

private actor HeldFactory: RecordingSessionSegmentFactory {
    let segment: FakeSegment
    private var entered = false
    private var waiting: CheckedContinuation<Void, Never>?
    private var gate: CheckedContinuation<Void, Never>?
    init(segment: FakeSegment) { self.segment = segment }
    func makeSegment(activeOffset: Double, previousEnds: [UUID: Double]) async throws -> any RecordingSessionSegment {
        entered = true; waiting?.resume(); waiting = nil
        await withCheckedContinuation { gate = $0 }
        return segment
    }
    func waitUntilEntered() async { if entered { return }; await withCheckedContinuation { waiting = $0 } }
    func release() { gate?.resume(); gate = nil }
}
private actor FakeJournal: RecordingSessionJournal {
    var records: [(PersistedRecordingState, Double)] = []
    var failState: PersistedRecordingState?
    func failNext(_ state: PersistedRecordingState) { failState = state }
    func persist(state: PersistedRecordingState, activeDuration: Double) async throws {
        if failState == state { failState = nil; throw TestError.expected }
        records.append((state, activeDuration))
    }
    func values() -> [(PersistedRecordingState, Double)] { records }
}

private actor HeldInitialJournal: RecordingSessionJournal {
    private var entered = false
    private var waiting: CheckedContinuation<Void, Never>?
    private var gate: CheckedContinuation<Void, Never>?
    private(set) var records: [PersistedRecordingState] = []
    func persist(state: PersistedRecordingState, activeDuration: Double) async throws {
        if state == .recording {
            entered = true; waiting?.resume(); waiting = nil
            await withCheckedContinuation { gate = $0 }
        }
        records.append(state)
    }
    func waitUntilEntered() async { if entered { return }; await withCheckedContinuation { waiting = $0 } }
    func release() { gate?.resume(); gate = nil }
}
private actor HeldResumeJournal: RecordingSessionJournal {
    private var recordingCount = 0
    private var entered = false
    private var waiting: CheckedContinuation<Void, Never>?
    private var gate: CheckedContinuation<Void, Never>?
    private(set) var records: [PersistedRecordingState] = []
    func persist(state: PersistedRecordingState, activeDuration: Double) async throws {
        if state == .recording {
            recordingCount += 1
            if recordingCount == 2 {
                entered = true; waiting?.resume(); waiting = nil
                await withCheckedContinuation { gate = $0 }
                throw TestError.expected
            }
        }
        records.append(state)
    }
    func waitUntilEntered() async { if entered { return }; await withCheckedContinuation { waiting = $0 } }
    func release() { gate?.resume(); gate = nil }
}

@main struct RecordingSessionCoordinatorCheck {
    static func main() async throws {
        let mic = UUID(), app = UUID()
        let start: [UUID: RecordingTrackOutcome] = [mic: .running, app: .running]
        var interrupted = RecordingCaptureDiagnostics()
        interrupted.sourceInterruptions = 1
        let interruptedStatus = RecordingTrackStatus(outcome: .finished, diagnostics: interrupted, writerFailed: false, end: 1)
        let first = FakeSegment(started: start, results: [
            [mic: status(.finished, 1), app: status(.stopFailed, nil)],
            [mic: interruptedStatus, app: status(.finished, 1.2)]
        ], time: 1.1, heldBegin: true)
        let second = FakeSegment(started: start, results: [
            [mic: status(.finished, 2.2), app: status(.finished, 2.25)]
        ], time: 2.1)
        let factory = FakeFactory([first, second])
        let journal = FakeJournal()
        let session = RecordingSessionCoordinator(factory: factory, journal: journal)
        let starting = Task { try await session.start() }
        await first.waitUntilBeginning()
        do { try await session.start(); fatalError("Concurrent start accepted") } catch RecordingSessionCoordinator.SessionError.invalidTransition {}
        do { try await session.pause(); fatalError("Pause during start accepted") } catch RecordingSessionCoordinator.SessionError.invalidTransition {}
        await first.release()
        try await starting.value
        let active = await session.snapshot()
        precondition(active.state == .recording && active.elapsed == 1.1)
        try await session.pause()
        let failedStop = await session.snapshot()
        precondition(failedStop.state == .cleanupRequired)
        do { try await session.resume(); fatalError("Resume before cleanup accepted") } catch RecordingSessionCoordinator.SessionError.invalidTransition {}
        try await session.retryCleanup()
        let paused = await session.snapshot()
        precondition(paused.state == .paused && paused.elapsed == 1.2)
        try await session.resume()
        let requests = await factory.values()
        precondition(requests.count == 2 && requests[1].0 == 1.2 && requests[1].1[mic] == 1 && requests[1].1[app] == 1.2)
        let resumed = await session.snapshot()
        precondition(resumed.state == .recording && resumed.elapsed == 2.1 && resumed.incompleteSourceIDs == [mic])
        try await session.stop()
        let finished = await session.snapshot()
        precondition(finished.state == .finished && finished.elapsed == 2.25 && finished.incompleteSourceIDs == [mic])
        do { try await session.stop(); fatalError("Duplicate stop accepted") } catch RecordingSessionCoordinator.SessionError.invalidTransition {}
        let writes = await journal.values()
        precondition(writes.count == 4 && writes[0].0 == .recording && writes[1].0 == .paused && writes[1].1 == 1.2 && writes[2].0 == .recording && writes[3].0 == .finished && writes[3].1 == 2.25)
        let firstCounts = await first.counts(), secondCounts = await second.counts()
        precondition(firstCounts.0 == 1 && firstCounts.1 == 2 && secondCounts.0 == 1 && secondCounts.1 == 1)

        let writerFailure = FakeSegment(started: start, results: [
            [mic: status(.finished, 3), app: status(.writerFailed, 3, writerFailed: true)]
        ], time: 3)
        let failing = RecordingSessionCoordinator(factory: FakeFactory([writerFailure]), journal: FakeJournal())
        try await failing.start()
        try await failing.stop()
        let failure = await failing.snapshot()
        precondition(failure.state == .failed && failure.tracks[app]?.writerFailed == true)
        // A metadata failure must not restart or re-stop a finished segment.
        let metadataSegment = FakeSegment(started: start, results: [
            [mic: status(.finished, 1), app: status(.finished, 1)]
        ], time: 1)
        let metadataJournal = FakeJournal(), metadataFactory = FakeFactory([metadataSegment])
        let metadataSession = RecordingSessionCoordinator(factory: metadataFactory, journal: metadataJournal)
        try await metadataSession.start()
        await metadataJournal.failNext(.paused)
        do { try await metadataSession.pause(); fatalError("Metadata failure ignored") } catch TestError.expected {}
        let pending = await metadataSession.snapshot()
        precondition(pending.state == .cleanupRequired)
        try await metadataSession.retryCleanup()
        let recovered = await metadataSession.snapshot()
        precondition(recovered.state == .paused && recovered.elapsed == 1)
        let metadataCounts = await metadataSegment.counts()
        precondition(metadataCounts.1 == 1, "Metadata retry must not stop capture twice")
        // A missing source on resume rolls the persistent state back to paused.
        do { try await metadataSession.resume(); fatalError("Missing segment accepted") } catch TestError.expected {}
        let afterMissing = await metadataSession.snapshot()
        let metadataWrites = await metadataJournal.values()
        precondition(afterMissing.state == .paused && metadataWrites.last?.0 == .paused)
        try await metadataSession.stop()
        let stoppedWhilePaused = await metadataSession.snapshot()
        precondition(stoppedWhilePaused.state == .finished)

        let failingJournal = FakeJournal(), untouchedFactory = FakeFactory([])
        await failingJournal.failNext(.recording)
        let failedBeforeStart = RecordingSessionCoordinator(factory: untouchedFactory, journal: failingJournal)
        do { try await failedBeforeStart.start(); fatalError("Journal failure ignored") } catch TestError.expected {}
        let notStarted = await failedBeforeStart.snapshot()
        let requestsAfterFailure = await untouchedFactory.values()
        precondition(notStarted.state == .idle && requestsAfterFailure.isEmpty)
        let startFailure = FakeSegment(started: start, results: [
            [mic: status(.finishedAfterStartFailure, 0), app: status(.finishedAfterStartFailure, 0)]
        ], time: 0, failBegin: true)
        let startFailureJournal = FakeJournal()
        let failedStart = RecordingSessionCoordinator(factory: FakeFactory([startFailure]), journal: startFailureJournal)
        do { try await failedStart.start(); fatalError("Segment start failure ignored") } catch TestError.expected {}
        let beforeCleanup = await failedStart.snapshot()
        precondition(beforeCleanup.state == .cleanupRequired)
        try await failedStart.retryCleanup()
        let afterCleanup = await failedStart.snapshot()
        let failureWrites = await startFailureJournal.values()
        precondition(afterCleanup.state == .failed && failureWrites.last?.0 == .failed)
        // An interruption after meeting creation but before start must not acquire capture.
        let idleJournal = FakeJournal(), idleFactory = FakeFactory([])
        let idleSession = RecordingSessionCoordinator(factory: idleFactory, journal: idleJournal)
        try await idleSession.stopForSystemInterruption()
        let idleState = await idleSession.snapshot()
        let idleWrites = await idleJournal.values(), idleRequests = await idleFactory.values()
        precondition(idleState.state == .failed && idleWrites.map(\.0) == [.recording, .failed] && idleRequests.isEmpty)
        do { try await idleSession.start(); fatalError("Interrupted idle session started") } catch RecordingSessionCoordinator.SessionError.invalidTransition {}
        // A system event while the initial journal is suspended must not
        // acquire capture or create a segment afterwards.
        let heldInitialJournal = HeldInitialJournal(), unusedFactory = FakeFactory([])
        let initialJournalSession = RecordingSessionCoordinator(factory: unusedFactory, journal: heldInitialJournal)
        let initialJournalStart = Task { try await initialJournalSession.start() }
        await heldInitialJournal.waitUntilEntered()
        try await initialJournalSession.stopForSystemInterruption()
        await heldInitialJournal.release()
        try await initialJournalStart.value
        let initialJournalState = await initialJournalSession.snapshot()
        let unusedRequests = await unusedFactory.values(), initialRecords = await heldInitialJournal.records
        precondition(initialJournalState.state == .failed && unusedRequests.isEmpty && initialRecords == [.recording, .failed])
        // A system event while the factory is suspended must dispose the
        // created segment without invoking its capture start.
        let unstartedSegment = FakeSegment(started: start, results: [
            [mic: status(.finishedAfterStartFailure, 0), app: status(.finishedAfterStartFailure, 0)]
        ], time: 0)
        let heldFactory = HeldFactory(segment: unstartedSegment)
        let beforeCapture = RecordingSessionCoordinator(factory: heldFactory, journal: FakeJournal())
        let preparing = Task { try await beforeCapture.start() }
        await heldFactory.waitUntilEntered()
        try await beforeCapture.stopForSystemInterruption()
        await heldFactory.release()
        try await preparing.value
        let unstartedCounts = await unstartedSegment.counts()
        let beforeCaptureState = await beforeCapture.snapshot()
        precondition(unstartedCounts.0 == 0 && unstartedCounts.1 == 1 && beforeCaptureState.state == .failed)
        // A lock or sleep during asynchronous startup must not leave capture running.
        let interruptedSegment = FakeSegment(started: start, results: [
            [mic: status(.finished, 1), app: status(.finished, 1)]
        ], time: 1, heldBegin: true)
        let interruptedSession = RecordingSessionCoordinator(factory: FakeFactory([interruptedSegment]), journal: FakeJournal())
        let interruptedStart = Task { try await interruptedSession.start() }
        await interruptedSegment.waitUntilBeginning()
        try await interruptedSession.stopForSystemInterruption()
        await interruptedSegment.release()
        try await interruptedStart.value
        let stoppedBySystem = await interruptedSession.snapshot()
        let interruptedCounts = await interruptedSegment.counts()
        precondition(stoppedBySystem.state == .finished && interruptedCounts.1 == 1)
        do { try await interruptedSession.resume(); fatalError("Interrupted recording resumed") } catch RecordingSessionCoordinator.SessionError.invalidTransition {}
        let resumeSegment = FakeSegment(started: start, results: [[mic: status(.finished, 1), app: status(.finished, 1)]], time: 1)
        let resumeJournal = HeldResumeJournal()
        let resumeFactory = FakeFactory([resumeSegment])
        let interruptedResume = RecordingSessionCoordinator(factory: resumeFactory, journal: resumeJournal)
        try await interruptedResume.start()
        try await interruptedResume.pause()
        let resumingTask = Task { try await interruptedResume.resume() }
        await resumeJournal.waitUntilEntered()
        try await interruptedResume.stopForSystemInterruption()
        await resumeJournal.release()
        do { try await resumingTask.value; fatalError("Failed journal write ignored") } catch TestError.expected {}
        let resumeFinal = await interruptedResume.snapshot()
        let resumeRecords = await resumeJournal.records
        let resumeRequests = await resumeFactory.values()
        precondition(resumeFinal.state == .finished && resumeRecords.last == .finished && resumeRequests.count == 1)

        let failingStartDuringInterruption = FakeSegment(started: start, results: [
            [mic: status(.finishedAfterStartFailure, 0), app: status(.finishedAfterStartFailure, 0)]
        ], time: 0, heldBegin: true, failBegin: true)
        let failingInterruptedSession = RecordingSessionCoordinator(factory: FakeFactory([failingStartDuringInterruption]), journal: FakeJournal())
        let failingInterruptedStart = Task { try await failingInterruptedSession.start() }
        await failingStartDuringInterruption.waitUntilBeginning()
        try await failingInterruptedSession.stopForSystemInterruption()
        await failingStartDuringInterruption.release()
        do { try await failingInterruptedStart.value; fatalError("Failed start accepted") } catch TestError.expected {}
        let failedInterruptedState = await failingInterruptedSession.snapshot()
        let failedInterruptedCounts = await failingStartDuringInterruption.counts()
        precondition(failedInterruptedState.state == .failed && failedInterruptedCounts.1 == 1)
        let heldFinish = HeldFinishSegment(started: start, result: [mic: status(.finished, 1), app: status(.finished, 1)])
        let pauseJournal = FakeJournal()
        let pausingSession = RecordingSessionCoordinator(factory: HeldFinishFactory(segment: heldFinish), journal: pauseJournal)
        try await pausingSession.start()
        let pauseTask = Task { try await pausingSession.pause() }
        await heldFinish.waitUntilFinishing()
        try await pausingSession.stopForSystemInterruption()
        await heldFinish.release()
        try await pauseTask.value
        let afterPauseInterruption = await pausingSession.snapshot()
        let finishCount = await heldFinish.finishCount
        let pauseWrites = await pauseJournal.values()
        precondition(afterPauseInterruption.state == .finished && finishCount == 1 && pauseWrites.last?.0 == .finished)
        print("Recording session coordinator checks passed")
    }
}
