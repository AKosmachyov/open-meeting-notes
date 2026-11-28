import Foundation

private enum FakeError: Error { case expected }
private struct FakeClock: RecordingMonotonicClock {
    let now: UInt64
    func nowNanoseconds() -> UInt64 { now }
}
private actor FakeSource: RecordingCaptureSource {
    var failStart = false
    var failStops = 0
    var starts = 0
    var stops = 0
    var report = RecordingCaptureDiagnostics()
    func setReport(_ value: RecordingCaptureDiagnostics) { report = value }
    func diagnostics() -> RecordingCaptureDiagnostics { report }
    func configure(failStart: Bool = false, failStops: Int = 0) { self.failStart = failStart; self.failStops = failStops }
    func start() throws { starts += 1; if failStart { throw FakeError.expected } }
    func stop() throws { stops += 1; if failStops > 0 { failStops -= 1; throw FakeError.expected } }
    func counts() -> (Int, Int) { (starts, stops) }
}
private actor StalledSource: RecordingCaptureSource {
    private var entered = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var gate: CheckedContinuation<Void, Never>?
    func start() {}
    func stop() async throws {
        entered = true; waiter?.resume(); waiter = nil
        await withCheckedContinuation { gate = $0 }
    }
    func waitUntilStopping() async { if entered { return }; await withCheckedContinuation { waiter = $0 } }
    func release() { gate?.resume(); gate = nil }
}
private actor FakeIngress: RecordingIngressFinishing {
    var ends: [Double] = []
    var shouldFail = false
    var failureStarts: [Double?] = []
    func failureValues() -> [Double?] { failureStarts }
    func finish(at end: Double, sourceFailureFrom start: Double?) throws { failureStarts.append(start); try finish(at: end) }
    func setFailure() { shouldFail = true }
    func writerHasFailed() -> Bool { shouldFail }
    func finish(at end: Double) throws { ends.append(end); if shouldFail { throw FakeError.expected } }
    func values() -> [Double] { ends }
}

@main struct RecordingPipelineCheck {
    static func main() async throws {
        let deferred = RecordingHostTimeline()
        let sharedCopy = deferred
        precondition(deferred.seconds(atHostNanoseconds: 1_000) == nil)
        let deferredFirst = FakeSource(), deferredSecond = FakeSource()
        let deferredPipeline = RecordingPipeline(timeline: deferred, clock: FakeClock(now: 5_000),
            microphone: RecordingTrack(sourceID: UUID(), source: deferredFirst, ingress: FakeIngress()),
            applicationAudio: RecordingTrack(sourceID: UUID(), source: deferredSecond, ingress: FakeIngress()))
        _ = try await deferredPipeline.start()
        precondition(sharedCopy.seconds(atHostNanoseconds: 5_000) == 0)
        precondition(sharedCopy.seconds(atHostNanoseconds: 1_000_005_000) == 1)
        precondition(!sharedCopy.arm(at: 8_000), "A timeline must not be silently re-armed")
        _ = try await deferredPipeline.stop()
        let invalidTimeline = RecordingHostTimeline()
        let invalidFirst = FakeSource(), invalidSecond = FakeSource()
        let invalidPipeline = RecordingPipeline(timeline: invalidTimeline, clock: FakeClock(now: UInt64.max),
            microphone: RecordingTrack(sourceID: UUID(), source: invalidFirst, ingress: FakeIngress()),
            applicationAudio: RecordingTrack(sourceID: UUID(), source: invalidSecond, ingress: FakeIngress()))
        do { _ = try await invalidPipeline.start(); fatalError("Invalid host clock accepted") }
        catch RecordingPipeline.PipelineError.invalidClock {}
        let invalidCounts = await invalidFirst.counts()
        precondition(invalidCounts.0 == 0, "Invalid clock must fail before starting a source")
        let invalidAdapter = PipelineRecordingSessionSegment(pipeline: invalidPipeline, timeline: invalidTimeline,
                                                              clock: FakeClock(now: UInt64.max))
        let disposed = try await invalidAdapter.finish()
        precondition(disposed.values.allSatisfy { $0.outcome == .finishedAfterStartFailure && $0.end == 0 })
        let afterDispose = await invalidFirst.counts()
        precondition(afterDispose.0 == 0 && afterDispose.1 == 0, "Unstarted source must not be stopped")
        let firstID = UUID(), secondID = UUID()
        let first = FakeSource(), second = FakeSource()
        let firstIngress = FakeIngress(), secondIngress = FakeIngress()
        let consumer = AudioConsumerHandoff(capacity: 1)
        let timeline = RecordingHostTimeline(originNanoseconds: 100)
        let pipeline = RecordingPipeline(timeline: timeline, clock: FakeClock(now: 1_000_000_100),
            microphone: RecordingTrack(sourceID: firstID, source: first, ingress: firstIngress),
            applicationAudio: RecordingTrack(sourceID: secondID, source: second, ingress: secondIngress, consumer: consumer))
        await second.setReport(RecordingCaptureDiagnostics(writerDroppedBlocks: 3, invalidTimestampBlocks: 1,
            invalidFormatBlocks: 0, writerClosedBlocks: 0, consumerDroppedBlocks: 2))
        let started = try await pipeline.start()
        precondition(started[firstID] == .running && started[secondID] == .running)
        await second.configure(failStops: 1)
        let liveStatus = await pipeline.status()
        precondition(liveStatus[secondID]?.diagnostics.writerDroppedBlocks == 3)
        precondition(liveStatus[secondID]?.diagnostics.consumerDroppedBlocks == 2)
        precondition(liveStatus[firstID]?.diagnostics == RecordingCaptureDiagnostics())
        let stopped = try await pipeline.stop()
        precondition(stopped[firstID] == .finished && stopped[secondID] == .stopFailed)
        let firstEnds = await firstIngress.values(), secondEnds = await secondIngress.values()
        precondition(firstEnds == [1] && secondEnds.isEmpty, "Never close ingress while a source may still produce")
        let block = RecordingAudioBlock(sourceID: secondID, start: 0, sampleRate: 8000, channels: 1,
                                        samples: Data(repeating: 0, count: 32))
        precondition(consumer.offer(block) == .accepted, "A failed source stop must not close its consumer")
        let retried = try await pipeline.stop()
        precondition(retried[firstID] == .finished && retried[secondID] == .finished)
        precondition(consumer.offer(block) == .closed, "A stopped source must close its consumer")
        var iterator = consumer.stream.makeAsyncIterator()
        let buffered = await iterator.next(), endOfStream = await iterator.next()
        precondition(buffered == block && endOfStream == nil, "Closing drains buffered processing audio")
        let finalStatus = await pipeline.status()
        precondition(finalStatus[secondID]?.outcome == .finished && finalStatus[secondID]?.diagnostics.invalidTimestampBlocks == 1)
        precondition(finalStatus[secondID]?.end == 1)
        let firstCounts = await first.counts(), secondCounts = await second.counts()
        precondition(firstCounts.1 == 1 && secondCounts.1 == 2)
        let retriedFirstEnds = await firstIngress.values(), retriedSecondEnds = await secondIngress.values()
        precondition(retriedFirstEnds == [1] && retriedSecondEnds == [1])
        do { _ = try await pipeline.stop(); fatalError("Finished pipeline accepted stop") } catch RecordingPipeline.PipelineError.invalidTransition {}

        let failingSource = FakeSource(), healthy = FakeSource()
        await failingSource.configure(failStart: true)
        let failedIngress = FakeIngress(), healthyIngress = FakeIngress()
        let partial = RecordingPipeline(timeline: timeline, clock: FakeClock(now: 2_000_000_100),
            microphone: RecordingTrack(sourceID: firstID, source: failingSource, ingress: failedIngress),
            applicationAudio: RecordingTrack(sourceID: secondID, source: healthy, ingress: healthyIngress))
        let partialStart = try await partial.start()
        precondition(partialStart[firstID] == .startFailed && partialStart[secondID] == .running)
        let failedStartCounts = await failingSource.counts()
        precondition(failedStartCounts.1 == 1, "Failed startup must immediately clean up partial resources")
        await healthyIngress.setFailure()
        let liveFailure = await partial.status()
        precondition(liveFailure[secondID]?.writerFailed == true && liveFailure[firstID]?.writerFailed == false)
        let partialStop = try await partial.stop()
        precondition(partialStop[firstID] == .finishedAfterStartFailure && partialStop[secondID] == .writerFailed)
        let failureIntervals = await failedIngress.failureValues()
        precondition(failureIntervals.count == 1 && failureIntervals[0] == 0, "Failed source start must mark its interval")
        let failedEnds = await failedIngress.values(), healthyEnds = await healthyIngress.values()
        precondition(failedEnds == [2] && healthyEnds == [2], "Both source ends must use the shared timeline")
        // A failed source in a resumed segment must not mark earlier audio as lost.
        let resumedFailure = FakeSource(), resumedHealthy = FakeSource()
        await resumedFailure.configure(failStart: true)
        let resumedIngress = FakeIngress(), resumedOtherIngress = FakeIngress()
        let resumedTimeline = RecordingHostTimeline(originNanoseconds: 100, activeOffset: 5)
        let resumedPipeline = RecordingPipeline(timeline: resumedTimeline, clock: FakeClock(now: 1_000_000_100),
            microphone: RecordingTrack(sourceID: firstID, source: resumedFailure, ingress: resumedIngress),
            applicationAudio: RecordingTrack(sourceID: secondID, source: resumedHealthy, ingress: resumedOtherIngress))
        _ = try await resumedPipeline.start()
        _ = try await resumedPipeline.stop()
        let resumedFailureStarts = await resumedIngress.failureValues()
        precondition(resumedFailureStarts.count == 1 && resumedFailureStarts[0] == 5)
        // Even when one source stop never returns promptly, the other source
        // must finish its independent writer without waiting for it.
        let fastSource = FakeSource(), slowSource = StalledSource()
        let fastIngress = FakeIngress(), slowIngress = FakeIngress()
        let independent = RecordingPipeline(timeline: timeline, clock: FakeClock(now: 3_000_000_100),
            microphone: RecordingTrack(sourceID: firstID, source: fastSource, ingress: fastIngress),
            applicationAudio: RecordingTrack(sourceID: secondID, source: slowSource, ingress: slowIngress))
        _ = try await independent.start()
        let stopTask = Task { try await independent.stop() }
        await slowSource.waitUntilStopping()
        var fastFinished = false
        for _ in 0..<1000 {
            if await fastIngress.values() == [3] { fastFinished = true; break }
            await Task.yield()
        }
        precondition(fastFinished, "Stalled source must not delay the other final commit")
        var visibleFinished = false
        for _ in 0..<1000 {
            if await independent.status()[firstID]?.outcome == .finished { visibleFinished = true; break }
            await Task.yield()
        }
        precondition(visibleFinished, "Finished source status must not wait for the stalled source")
        let slowEnds = await slowIngress.values()
        precondition(slowEnds.isEmpty)
        await slowSource.release()
        let independentResult = try await stopTask.value
        precondition(independentResult[firstID] == .finished && independentResult[secondID] == .finished)
        // A consumer can reconstruct source-specific holes, including the
        // final dropped block, without blocking or instrumenting the writer.
        var tracker = AudioConsumerGapTracker(sourceID: firstID)
        func audio(_ start: Double) -> RecordingAudioBlock {
            RecordingAudioBlock(sourceID: firstID, start: start, sampleRate: 8000, channels: 1,
                                samples: Data(repeating: 0, count: 3200)) // 0.1 seconds
        }
        let firstGap = try tracker.observe(audio(0))
        precondition(firstGap == nil)
        let middleGap = try tracker.observe(audio(0.2))
        precondition(middleGap?.sourceID == firstID && abs(middleGap!.range.start - 0.1) < 0.000001 && abs(middleGap!.range.end - 0.2) < 0.000001)
        let trailingGap = try tracker.finish(at: 0.4)
        precondition(trailingGap?.sourceID == firstID && abs(trailingGap!.range.start - 0.3) < 0.000001 && trailingGap!.range.end == 0.4)
        do { _ = try tracker.observe(audio(0.1)); fatalError("Out-of-order consumer audio accepted") }
        catch AudioConsumerGapTracker.TrackingError.outOfOrder {}
        print("Recording pipeline checks passed")
    }
}
