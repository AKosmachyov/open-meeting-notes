import Foundation

/// Routes one capture stream to successive bounded consumers. The router never
/// performs inference and can keep draining while an engine loads or stops.
actor LiveSourceSwitchboard {
    nonisolated let input: AudioConsumerHandoff
    private let store: any GenerationAwareLiveTranscriptStore
    private let meetingID: UUID
    private let sourceID: UUID
    private let request: LiveTranscriptionRequest
    private let nextGeneration: @Sendable () async -> UInt64
    private var destination: AudioConsumerHandoff?
    private var active: LiveTranscriptionCoordinator?
    private var previous: [LiveTranscriptionCoordinator] = []
    private var lastRouted: Double
    private var missingStart: Double?
    private var switching = false
    private var failed = false
    private var sequence: UInt64 = 0
    private var inputDone = false
    private var endTime: Double?
    private var routerTask: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    private var selectedTranscriber: (any LiveTranscribing)?
    private var recoveryAttempts = 0
    private var healthySince: ContinuousClock.Instant?
    private var centralGapCount = 0
    private var gapPersistenceFailed = false

    init(input: AudioConsumerHandoff, store: any GenerationAwareLiveTranscriptStore,
         meetingID: UUID, sourceID: UUID, request: LiveTranscriptionRequest,
         startTime: Double, nextGeneration: @escaping @Sendable () async -> UInt64) {
        precondition(startTime.isFinite && startTime >= 0)
        self.input = input; self.store = store; self.meetingID = meetingID; self.sourceID = sourceID
        self.request = request; self.lastRouted = startTime; self.nextGeneration = nextGeneration
    }
    func start(_ initial: any LiveTranscribing) {
        guard routerTask == nil, endTime == nil else { return }
        routerTask = Task {
            for await block in input.stream { self.route(block) }
            await self.inputFinished()
        }
        let expected = sequence
        recoveryTask = Task { await self.monitorRecovery() }
        Task { await self.installInitial(initial, ifUnchanged: expected) }
    }
    private func installInitial(_ initial: any LiveTranscribing, ifUnchanged expected: UInt64) async {
        // A user switch may arrive before the bootstrap task is scheduled.
        // The initial model must never replace that newer selection.
        guard sequence == expected, endTime == nil else { return }
        _ = await replace(with: initial)
    }
    /// Returns after the generation is fenced and the new consumer is queued;
    /// provider loading continues asynchronously in that consumer.
    func replace(with transcriber: any LiveTranscribing) async -> Bool {
        recoveryAttempts = 0
        healthySince = nil
        return await install(transcriber)
    }

    private func install(_ transcriber: any LiveTranscribing) async -> Bool {
        guard endTime == nil else { return false }
        selectedTranscriber = transcriber
        sequence &+= 1
        let attempt = sequence
        switching = true; failed = false
        let boundary = lastRouted
        let old = active
        if let old { previous.append(old) }
        active = nil; destination = nil
        if missingStart == nil { missingStart = boundary }
        if let old { await old.retire(at: boundary) }
        guard attempt == sequence, endTime == nil else { return false }
        let generation = await nextGeneration()
        guard attempt == sequence, endTime == nil else { return false }
        do { try await store.setLiveGeneration(meetingID: meetingID, revisionID: request.inputRevisionID, sourceID: sourceID, generation: generation) }
        catch {
            if attempt == sequence { switching = false; failed = true }
            return false
        }
        guard attempt == sequence, endTime == nil else { return false }
        let start = lastRouted
        // Model loading can outlast this queue. Keep the recent audio so the
        // recognizer starts after the skipped interval and can continue live.
        let handoff = AudioConsumerHandoff(capacity: 32, keepNewest: true)
        let coordinator = LiveTranscriptionCoordinator(handoff: handoff, transcriber: transcriber,
            request: request, store: store, meetingID: meetingID, sourceID: sourceID, startTime: start, generation: generation)
        active = coordinator; destination = handoff; switching = false
        let gapStart = missingStart; missingStart = nil
        await coordinator.start()
        if let gapStart, start > gapStart { await recordGap(start: gapStart, end: start, reason: .loading) }
        return true
    }
    /// Restart a failed stream without blocking capture. A fresh generation
    /// fences late results from the old stream; its uncertain interval remains
    /// marked for recovery from the durable audio. Bound repeated failures to
    /// avoid continually loading an unusable model.
    private func monitorRecovery() async {
        while !Task.isCancelled && endTime == nil {
            do { try await Task.sleep(for: .milliseconds(500)) } catch { break }
            guard endTime == nil, !switching, let current = active else { continue }
            let expected = sequence
            let status = await current.snapshot()
            guard endTime == nil, sequence == expected, !switching else { continue }
            if status.state == .active || status.state == .delayed {
                if healthySince == nil { healthySince = .now }
                if let healthySince, healthySince.duration(to: .now) >= .seconds(10) {
                    recoveryAttempts = 0
                }
            } else {
                healthySince = nil
                guard (status.state == .failed || status.state == .unavailable),
                      !status.persistenceFailed, recoveryAttempts < 3,
                      let transcriber = selectedTranscriber else { continue }
                recoveryAttempts += 1
                _ = await install(transcriber)
            }
        }
    }

    func snapshot() async -> LiveTranscriptionSnapshot {
        var priorGaps = centralGapCount
        var priorStorageFailure = gapPersistenceFailed
        for coordinator in previous {
            let status = await coordinator.snapshot()
            priorGaps += status.gapCount
            priorStorageFailure = priorStorageFailure || status.persistenceFailed
        }
        if let active {
            let value = await active.snapshot()
            return .init(state: value.state, hypothesis: value.hypothesis, latestFinal: value.latestFinal,
                         gapCount: priorGaps + value.gapCount, persistenceFailed: priorStorageFailure || value.persistenceFailed)
        }
        return .init(state: failed ? .unavailable : .loading, hypothesis: nil, latestFinal: nil,
                     gapCount: priorGaps, persistenceFailed: priorStorageFailure)
    }
    func waitUntilFinished() async {
        await routerTask?.value
        for coordinator in previous { await coordinator.waitUntilFinished() }
        await active?.waitUntilFinished()
    }
    /// Call outside the recording stop path. Buffered capture input drains first.
    func end(at end: Double) async {
        guard end.isFinite, end >= 0, endTime == nil else { return }
        endTime = end; sequence &+= 1
        recoveryTask?.cancel(); recoveryTask = nil
        input.finish()
        if inputDone { await finishActive(end: max(end, lastRouted)) }
    }
    private func route(_ block: RecordingAudioBlock) {
        guard block.isValid, block.sourceID == sourceID else { return }
        if block.start > lastRouted + 2 / block.sampleRate {
            let start = lastRouted, end = block.start
            Task { await self.recordGap(start: start, end: end, reason: .dropped) }
        }
        lastRouted = max(lastRouted, block.end)
        guard let destination else {
            if missingStart == nil { missingStart = block.start }
            return
        }
        // Destination overflow is independently detected by the downstream
        // coordinator from source timestamps and its final tail boundary.
        _ = destination.offer(block)
    }
    private func inputFinished() async {
        inputDone = true
        if let endTime { await finishActive(end: max(endTime, lastRouted)) }
        routerTask = nil
    }
    private func finishActive(end: Double) async {
        if let missingStart, end > missingStart {
            self.missingStart = nil
            await recordGap(start: missingStart, end: end, reason: failed ? .unavailable : .loading)
        }
        if let active { await active.end(at: end) }
    }
    private func recordGap(start: Double, end: Double, reason: LiveTranscriptGap.Reason) async {
        guard start.isFinite, end.isFinite, start >= 0, end > start else { return }
        centralGapCount += 1
        do {
            try await store.appendLiveGap(meetingID: meetingID, revisionID: request.inputRevisionID,
                gap: .init(id: UUID(), sourceID: sourceID, range: .init(start: start, end: end), reason: reason))
        } catch { gapPersistenceFailed = true }
    }
}
