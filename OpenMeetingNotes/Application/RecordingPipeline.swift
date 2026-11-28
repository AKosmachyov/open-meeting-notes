import Foundation

struct RecordingTrack: Sendable {
    let sourceID: UUID
    let source: any RecordingCaptureSource
    let ingress: any RecordingIngressFinishing
    let consumer: AudioConsumerHandoff?

    init(sourceID: UUID, source: any RecordingCaptureSource, ingress: any RecordingIngressFinishing,
         consumer: AudioConsumerHandoff? = nil) {
        self.sourceID = sourceID
        self.source = source
        self.ingress = ingress
        self.consumer = consumer
    }
}

nonisolated enum RecordingTrackOutcome: Equatable, Sendable {
    case running
    case startFailed
    case finished
    case finishedAfterStartFailure
    case stopFailed
    case writerFailed
}

struct RecordingTrackStatus: Equatable, Sendable {
    let outcome: RecordingTrackOutcome
    let diagnostics: RecordingCaptureDiagnostics
    let writerFailed: Bool
    /// Session-relative timestamp after this source stopped; nil until known.
    let end: Double?
}

/// Coordinates source lifetimes only. User-facing controls and pause semantics
/// belong to the recording-session task; no provider or UI types enter here.
actor RecordingPipeline {
    enum PipelineError: Error { case invalidTransition, invalidClock }
    private enum State { case ready, starting, running, stopping, cleanupRequired, finished }
    private struct TrackState: Sendable {
        let track: RecordingTrack
        var startFailed = false
        var sourceStopped = false
        var outcome: RecordingTrackOutcome = .running
        var terminal = false
        var end: Double?
    }

    private let timeline: RecordingHostTimeline
    private let clock: any RecordingMonotonicClock
    private var tracks: [TrackState]
    private var state: State = .ready

    init(timeline: RecordingHostTimeline, clock: any RecordingMonotonicClock,
         microphone: RecordingTrack, applicationAudio: RecordingTrack) {
        precondition(microphone.sourceID != applicationAudio.sourceID)
        self.timeline = timeline
        self.clock = clock
        tracks = [TrackState(track: microphone), TrackState(track: applicationAudio)]
    }

    func start() async throws -> [UUID: RecordingTrackOutcome] {
        guard state == .ready else { throw PipelineError.invalidTransition }
        guard timeline.arm(at: clock.nowNanoseconds()) else { throw PipelineError.invalidClock }
        state = .starting
        let first = tracks[0].track.source
        let second = tracks[1].track.source
        async let firstStarted = Self.startSource(first)
        async let secondStarted = Self.startSource(second)
        let results = await [firstStarted, secondStarted]
        for index in tracks.indices {
            if case .failed(let stopped) = results[index] {
                tracks[index].startFailed = true
                tracks[index].sourceStopped = stopped
                tracks[index].outcome = .startFailed
            }
        }
        state = .running
        return outcomes()
    }

    /// Stops sources concurrently, then finishes only sources that really stopped.
    /// Failed stops retain their writer ingress and can be retried without stopping
    /// the already-finished source again. Writer failures remain visible for recovery.
    func stop() async throws -> [UUID: RecordingTrackOutcome] {
        guard state == .running || state == .cleanupRequired else { throw PipelineError.invalidTransition }
        state = .stopping
        let first = tracks[0]
        let second = tracks[1]
        let timeline = self.timeline
        let clock = self.clock
        // Each source stops and finalizes independently. A stuck source cannot
        // prevent the other source from committing its final chunk.
        let invalidClock = await withTaskGroup(of: (Int, StopResult).self, returning: Bool.self) { group in
            group.addTask { (0, await Self.stopAndFinish(first, timeline: timeline, clock: clock)) }
            group.addTask { (1, await Self.stopAndFinish(second, timeline: timeline, clock: clock)) }
            var invalidClock = false
            for await (index, result) in group {
                switch result {
                case .alreadyTerminal: break
                case .stopFailed:
                    tracks[index].outcome = .stopFailed
                case .invalidClock:
                    tracks[index].sourceStopped = true
                    invalidClock = true
                case .finished(let end):
                    tracks[index].sourceStopped = true
                    tracks[index].terminal = true
                    tracks[index].end = end
                    tracks[index].outcome = tracks[index].startFailed ? .finishedAfterStartFailure : .finished
                case .writerFailed(let end):
                    tracks[index].sourceStopped = true
                    tracks[index].terminal = true
                    tracks[index].end = end
                    tracks[index].outcome = .writerFailed
                }
            }
            return invalidClock
        }
        state = tracks.allSatisfy(\.terminal) ? .finished : .cleanupRequired
        if invalidClock { throw PipelineError.invalidClock }
        return outcomes()
    }

    /// Releases writers if start failed before either source was launched (for
    /// example an invalid clock). No capture source is started or stopped.
    func discardUnstarted() async throws {
        guard state == .ready else { throw PipelineError.invalidTransition }
        state = .stopping
        let first = tracks[0].track
        let second = tracks[1].track
        let end = timeline.activeStart
        async let firstOK = Self.finishUnstarted(first, end: end)
        async let secondOK = Self.finishUnstarted(second, end: end)
        let results = await [firstOK, secondOK]
        for index in tracks.indices {
            tracks[index].sourceStopped = true
            tracks[index].startFailed = true
            tracks[index].terminal = true
            tracks[index].end = end
            tracks[index].outcome = results[index] ? .finishedAfterStartFailure : .writerFailed
        }
        state = .finished
    }

    private nonisolated static func finishUnstarted(_ track: RecordingTrack, end: Double) async -> Bool {
        track.consumer?.finish()
        do { try await track.ingress.finish(at: end, sourceFailureFrom: nil); return true }
        catch { return false }
    }

    /// Source-specific counters can be queried during capture and after stop.
    /// They never contain samples or error descriptions from external APIs.
    func status() async -> [UUID: RecordingTrackStatus] {
        let current = tracks
        async let first = current[0].track.source.diagnostics()
        async let second = current[1].track.source.diagnostics()
        async let firstWriter = current[0].track.ingress.writerHasFailed()
        async let secondWriter = current[1].track.ingress.writerHasFailed()
        let diagnostics = await [first, second]
        let writerFailures = await [firstWriter, secondWriter]
        return Dictionary(uniqueKeysWithValues: current.indices.map {
            (current[$0].track.sourceID, RecordingTrackStatus(outcome: current[$0].outcome, diagnostics: diagnostics[$0], writerFailed: writerFailures[$0], end: current[$0].end))
        })
    }

    private func outcomes() -> [UUID: RecordingTrackOutcome] {
        Dictionary(uniqueKeysWithValues: tracks.map { ($0.track.sourceID, $0.outcome) })
    }

    private enum StartResult { case started, failed(stopped: Bool) }

    private nonisolated static func startSource(_ source: any RecordingCaptureSource) async -> StartResult {
        do { try await source.start(); return .started }
        catch {
            // A failed start may still own partially acquired capture resources.
            do { try await source.stop(); return .failed(stopped: true) }
            catch { return .failed(stopped: false) }
        }
    }

    private enum StopResult { case alreadyTerminal, stopFailed, invalidClock, finished(Double), writerFailed(Double) }

    private nonisolated static func stopAndFinish(_ state: TrackState, timeline: RecordingHostTimeline,
                                                   clock: any RecordingMonotonicClock) async -> StopResult {
        if state.terminal { return .alreadyTerminal }
        if !state.sourceStopped {
            do { try await state.track.source.stop() } catch { return .stopFailed }
        }
        state.track.consumer?.finish()
        guard let end = timeline.seconds(atHostNanoseconds: clock.nowNanoseconds()) else { return .invalidClock }
        let diagnostics = await state.track.source.diagnostics()
        let failureStart = state.startFailed ? timeline.activeStart : diagnostics.sourceFailureStart
        do { try await state.track.ingress.finish(at: end, sourceFailureFrom: failureStart); return .finished(end) }
        catch { return .writerFailed(end) }
    }
}
