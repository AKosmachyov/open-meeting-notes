import Foundation

/// A segment owns one fresh set of capture resources and writers. It reports
/// original active-time coordinates, not wall time spent paused.
protocol RecordingSessionSegment: Sendable {
    func begin() async throws -> [UUID: RecordingTrackOutcome]
    func finish() async throws -> [UUID: RecordingTrackStatus]
    func currentActiveTime() async -> Double?
    func currentStatus() async -> [UUID: RecordingTrackStatus]
}

extension RecordingSessionSegment {
    func currentStatus() async -> [UUID: RecordingTrackStatus] { [:] }
}

protocol RecordingSessionSegmentFactory: Sendable {
    func makeSegment(activeOffset: Double, previousEnds: [UUID: Double]) async throws -> any RecordingSessionSegment
}

protocol RecordingSessionJournal: Sendable {
    func persist(state: PersistedRecordingState, activeDuration: Double) async throws
}

nonisolated enum RecordingSessionState: Equatable, Sendable {
    case idle, starting, recording, pausing, paused, resuming, stopping, cleanupRequired, finished, failed
}

struct RecordingSessionSnapshot: Sendable {
    let state: RecordingSessionState
    let elapsed: Double
    let outcomes: [UUID: RecordingTrackOutcome]
    let tracks: [UUID: RecordingTrackStatus]
    let incompleteSourceIDs: Set<UUID>
}

/// Serializes UI commands before awaiting capture operations. A failed stop is
/// retried against the same segment; a resume never overlaps that cleanup.
actor RecordingSessionCoordinator {
    enum SessionError: Error { case invalidTransition, invalidSegmentResult }
    private enum StopDestination { case paused, finished, failed }
    private let factory: any RecordingSessionSegmentFactory
    private let journal: any RecordingSessionJournal
    private var state: RecordingSessionState = .idle
    private var segment: (any RecordingSessionSegment)?
    private var expectedSources: Set<UUID> = []
    private var previousEnds: [UUID: Double] = [:]
    private var savedElapsed: Double = 0
    private var transitionElapsed: Double = 0
    private var outcomes: [UUID: RecordingTrackOutcome] = [:]
    private var tracks: [UUID: RecordingTrackStatus] = [:]
    private var incompleteSourceIDs: Set<UUID> = []
    private var pendingDestination: StopDestination?
    private var pendingMetadata: (PersistedRecordingState, RecordingSessionState)?
    private var segmentGeneration = 0
    private var systemStopRequested = false

    init(factory: any RecordingSessionSegmentFactory, journal: any RecordingSessionJournal) {
        self.factory = factory
        self.journal = journal
    }

    func start() async throws {
        guard state == .idle, !systemStopRequested else { throw SessionError.invalidTransition }
        state = .starting
        try await beginSegment(recoverTo: .failed)
    }

    func resume() async throws {
        guard state == .paused, !systemStopRequested else { throw SessionError.invalidTransition }
        state = .resuming
        try await beginSegment(recoverTo: .paused)
    }

    func pause() async throws {
        guard state == .recording else { throw SessionError.invalidTransition }
        pendingDestination = .paused
        state = .pausing
        try await finishSegment()
        if systemStopRequested && state == .paused { try await stop() }
    }

    /// Remember an interruption even while another transition owns the segment.
    /// That transition finishes the session when it reaches a safe boundary.
    func stopForSystemInterruption() async throws {
        systemStopRequested = true
        switch state {
        case .idle:
            // A meeting may already exist while its first segment is being
            // prepared. Record a terminal failure without acquiring capture.
            state = .starting
            do { try await journal.persist(state: .recording, activeDuration: 0) }
            catch { state = .idle; throw error }
            try await persistCompletion(.failed, destination: .failed)
        case .recording, .paused:
            try await stop()
        case .cleanupRequired:
            if pendingDestination == .paused { pendingDestination = .finished }
            if let pending = pendingMetadata, pending.1 == .paused {
                try await retryCleanup()
                if state == .paused { try await stop() }
            } else { try await retryCleanup() }
        default:
            break
        }
    }

    func stop() async throws {
        if state == .paused {
            state = .stopping
            try await persistCompletion(.finished, destination: .finished)
            return
        }
        guard state == .recording else { throw SessionError.invalidTransition }
        pendingDestination = .finished
        state = .stopping
        try await finishSegment()
    }

    func retryCleanup() async throws {
        guard state == .cleanupRequired else { throw SessionError.invalidTransition }
        if let pending = pendingMetadata {
            state = .stopping
            try await persistCompletion(pending.0, destination: pending.1)
            if systemStopRequested && state == .paused { try await stop() }
            return
        }
        guard pendingDestination != nil else { throw SessionError.invalidTransition }
        state = pendingDestination == .paused ? .pausing : .stopping
        try await finishSegment()
        if systemStopRequested && state == .paused { try await stop() }
    }

    func snapshot() async -> RecordingSessionSnapshot {
        if state == .recording, let currentSegment = segment {
            let generation = segmentGeneration
            async let time = currentSegment.currentActiveTime()
            async let status = currentSegment.currentStatus()
            let (current, liveTracks) = await (time, status)
            // A pause/stop may have completed while diagnostics were read.
            if state == .recording && generation == segmentGeneration {
                if Set(liveTracks.keys) == expectedSources {
                    tracks = liveTracks
                    outcomes = liveTracks.mapValues(\.outcome)
                }
                let elapsed = current.flatMap { $0.isFinite ? max(savedElapsed, $0) : nil } ?? savedElapsed
                return RecordingSessionSnapshot(state: state, elapsed: elapsed, outcomes: outcomes, tracks: tracks, incompleteSourceIDs: incompleteSourceIDs)
            }
        }
        let elapsed = (state == .pausing || state == .stopping || state == .cleanupRequired)
            ? max(savedElapsed, transitionElapsed) : savedElapsed
        return RecordingSessionSnapshot(state: state, elapsed: elapsed, outcomes: outcomes, tracks: tracks, incompleteSourceIDs: incompleteSourceIDs)
    }

    private func beginSegment(recoverTo: RecordingSessionState) async throws {
        do { try await journal.persist(state: .recording, activeDuration: savedElapsed) }
        catch {
            let original = error
            if systemStopRequested && recoverTo == .paused {
                try await persistCompletion(.finished, destination: .finished)
            } else {
                state = recoverTo == .paused ? .paused : .idle
            }
            throw original
        }
        if systemStopRequested {
            let destination: RecordingSessionState = recoverTo == .paused ? .finished : .failed
            try await persistCompletion(recoverTo == .paused ? .finished : .failed, destination: destination)
            return
        }
        let created: any RecordingSessionSegment
        do { created = try await factory.makeSegment(activeOffset: savedElapsed, previousEnds: previousEnds) }
        catch {
            let destination: RecordingSessionState = recoverTo == .paused ? (systemStopRequested ? .finished : .paused) : .failed
            let persisted: PersistedRecordingState = recoverTo == .paused ? (systemStopRequested ? .finished : .paused) : .failed
            try await persistCompletion(persisted, destination: destination)
            throw error
        }
        segment = created
        segmentGeneration += 1
        if systemStopRequested {
            // The factory may have allocated writer queues while an event was
            // delivered. Dispose those resources without starting either source.
            pendingDestination = recoverTo == .paused ? .finished : .failed
            state = .stopping
            try await finishSegment()
            return
        }
        do {
            let started = try await created.begin()
            guard !started.isEmpty, expectedSources.isEmpty || Set(started.keys) == expectedSources else {
                throw SessionError.invalidSegmentResult
            }
            expectedSources = Set(started.keys)
            outcomes = started
            state = .recording
        } catch {
            // Begin may have partially acquired resources. Do not allow another
            // segment until cleanup succeeds, even if the begin call threw.
            let original = error
            pendingDestination = recoverTo == .paused ? (systemStopRequested ? .finished : .paused) : .failed
            state = .cleanupRequired
            if systemStopRequested { try await retryCleanup() }
            throw original
        }
        if systemStopRequested && state == .recording { try await stop() }
    }

    private func finishSegment() async throws {
        guard let segment, let destination = pendingDestination else { throw SessionError.invalidTransition }
        if let now = await segment.currentActiveTime(), now.isFinite { transitionElapsed = max(savedElapsed, now) }
        let result: [UUID: RecordingTrackStatus]
        do { result = try await segment.finish() }
        catch { state = .cleanupRequired; throw error }
        tracks = result
        for (id, track) in result {
            let d = track.diagnostics
            if track.outcome == .finishedAfterStartFailure || track.outcome == .writerFailed || track.writerFailed ||
                d.writerClosedBlocks > 0 || d.writerDroppedBlocks > 0 || d.invalidTimestampBlocks > 0 ||
                d.invalidFormatBlocks > 0 || d.sourceSelectionChanged || d.sourceMonitoringUnavailable ||
                d.sourceInterruptions > 0 || d.sourceRuntimeErrors > 0 || d.sourceSuppressedBlocks > 0 {
                incompleteSourceIDs.insert(id)
            }
        }
        outcomes = result.mapValues(\.outcome)
        guard !result.isEmpty, expectedSources.isEmpty || Set(result.keys) == expectedSources else {
            state = .cleanupRequired
            throw SessionError.invalidSegmentResult
        }
        guard result.values.allSatisfy({ $0.outcome != .stopFailed && $0.outcome != .running && $0.outcome != .startFailed }) else {
            state = .cleanupRequired
            return
        }
        guard result.values.allSatisfy({ $0.end?.isFinite == true && $0.end! >= savedElapsed }) else {
            state = .cleanupRequired
            throw SessionError.invalidSegmentResult
        }
        previousEnds = result.mapValues { $0.end! }
        savedElapsed = max(savedElapsed, previousEnds.values.max() ?? savedElapsed)
        transitionElapsed = savedElapsed
        self.segment = nil
        pendingDestination = nil
        if destination == .failed || result.values.contains(where: { $0.outcome == .writerFailed || $0.writerFailed }) {
            try await persistCompletion(.failed, destination: .failed)
        } else if destination == .paused {
            try await persistCompletion(.paused, destination: .paused)
        } else {
            try await persistCompletion(.finished, destination: .finished)
        }
    }

    private func persistCompletion(_ persisted: PersistedRecordingState, destination: RecordingSessionState) async throws {
        do {
            try await journal.persist(state: persisted, activeDuration: savedElapsed)
            pendingMetadata = nil
            state = destination
        } catch {
            pendingMetadata = (persisted, destination)
            state = .cleanupRequired
            throw error
        }
    }
}

/// Production adapter; the timeline and pipeline are created together so both
/// tracks and the displayed estimate share one segment origin.
struct PipelineRecordingSessionSegment: RecordingSessionSegment {
    let pipeline: RecordingPipeline
    let timeline: RecordingHostTimeline
    let clock: any RecordingMonotonicClock
    func begin() async throws -> [UUID: RecordingTrackOutcome] { try await pipeline.start() }
    func finish() async throws -> [UUID: RecordingTrackStatus] {
        do { _ = try await pipeline.stop() }
        catch RecordingPipeline.PipelineError.invalidTransition {
            // start() can fail before arming its clock or launching sources.
            try await pipeline.discardUnstarted()
        }
        return await pipeline.status()
    }
    func currentActiveTime() async -> Double? { timeline.seconds(atHostNanoseconds: clock.nowNanoseconds()) }
    func currentStatus() async -> [UUID: RecordingTrackStatus] { await pipeline.status() }
}


/// Mutable only between capture segments. Stable track IDs continue to identify
/// the microphone and application tracks across source changes.
actor RecordingSourceSelection {
    private var microphone: String
    private var application: String
    init(microphone: String, application: String) {
        self.microphone = microphone; self.application = application
    }
    func get() -> (microphone: String, application: String) { (microphone, application) }
    func set(microphone: String, application: String) { self.microphone = microphone; self.application = application }
}

nonisolated struct RecordingSessionHandle: Sendable {
    let meetingID: UUID
    let microphoneID: UUID
    let applicationID: UUID
    let coordinator: RecordingSessionCoordinator
    let live: LiveSessionRegistry?
    let sources: RecordingSourceSelection?

    init(meetingID: UUID, microphoneID: UUID, applicationID: UUID,
         coordinator: RecordingSessionCoordinator, live: LiveSessionRegistry? = nil, sources: RecordingSourceSelection? = nil) {
        self.meetingID = meetingID; self.microphoneID = microphoneID; self.applicationID = applicationID
        self.coordinator = coordinator; self.live = live; self.sources = sources
    }
}
