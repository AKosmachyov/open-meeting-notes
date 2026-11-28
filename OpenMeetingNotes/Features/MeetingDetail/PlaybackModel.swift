import Foundation
import Observation

@MainActor @Observable final class PlaybackModel {
    enum State: Equatable { case idle, loading, ready, failed }
    private let transport: any AudioPlaybackTransport
    private let loadWaveform: ((PlaybackPlan) async -> [Float])?
    private var waveformTask: Task<Void, Never>?
    private(set) var waveform: [Float] = []
    private var meetingID: UUID?
    private var generation = 0
    private var ticker: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var pendingPreview: AudioRange?
    private var lastPreview: ContinuousClock.Instant?
    private var isPreviewing = false
    private var timeline: ActiveAudioTimeline?
    private(set) var state: State = .idle
    private(set) var failureMessage: String?
    private(set) var sourceID: UUID?
    private(set) var position = 0.0
    private(set) var duration = 0.0
    private(set) var unavailableChunkCount = 0
    private(set) var isPlaying = false
    private(set) var rate = 1.0
    private(set) var volumeBoost = 1.0
    static let availableRates: [Double] = [1, 1.25, 1.5, 2]
    var originalPosition: Double? { timeline?.originalTime(forActive: position) }

    init(transport: any AudioPlaybackTransport, loadWaveform: ((PlaybackPlan) async -> [Float])? = nil) {
        self.transport = transport
        self.loadWaveform = loadWaveform
    }

    func select(sourceID: UUID?, meeting: Meeting) async {
        cancelPreview()
        generation += 1
        let token = generation
        ticker?.cancel()
        waveformTask?.cancel(); waveform = []
        transport.stop()
        if meetingID != meeting.id {
            rate = 1
            volumeBoost = 1
            meetingID = meeting.id
        }
        self.sourceID = sourceID
        position = 0; duration = 0; unavailableChunkCount = 0; isPlaying = false; state = .loading; timeline = nil; failureMessage = nil
        do {
            let plan = try PlaybackPlan(meeting: meeting, sourceID: sourceID)
            try await transport.prepare(plan: plan)
            guard token == generation, !Task.isCancelled else { return }
            try transport.setRate(rate)
            try transport.setVolumeBoost(volumeBoost)
            duration = transport.duration
            timeline = plan.timeline
            unavailableChunkCount = transport.unavailableChunkCount
            state = .ready
            if let loadWaveform {
                waveformTask = Task {
                    let values = await loadWaveform(plan)
                    guard !Task.isCancelled, token == generation else { return }
                    waveform = values
                }
            }
        } catch is CancellationError { return }
        catch {
            if token == generation {
                if case PlaybackPreparationError.tooManyOpenFiles = error {
                    failureMessage = "This recording has too many audio chunks to play at once. Try selecting one audio source."
                }
                state = .failed
            }
        }
    }

    func seekTarget(for segment: TimedTranscriptSegment, revision: TranscriptRevision, meeting: Meeting) -> Double? {
        guard state == .ready, revision.sourceAudioRevisionID == meeting.audioRevisionID,
              let range = segment.originalRange, let timeline,
              let audible = timeline.intersection(range) else { return nil }
        return timeline.activeTime(forOriginal: audible.start)
    }
    /// Map a timed speaker passage into the active recording, respecting the current trim.
    func sampleRange(for segment: TimedTranscriptSegment, revision: TranscriptRevision, meeting: Meeting) -> AudioRange? {
        guard state == .ready, revision.sourceAudioRevisionID == meeting.audioRevisionID,
              let range = segment.originalRange, let timeline,
              let audible = timeline.intersection(range),
              let start = timeline.activeTime(forOriginal: audible.start),
              let end = timeline.activeTime(forOriginal: audible.end) else { return nil }
        let upper = min(duration, end, start + 4)
        guard upper > start else { return nil }
        return AudioRange(start: start, end: upper)
    }

    /// Prefer a longer audible passage over a brief opening line for this speaker.
    func bestSample(in segments: [TimedTranscriptSegment], revision: TranscriptRevision, meeting: Meeting) -> TimedTranscriptSegment? {
        var best: TimedTranscriptSegment?
        var longest = 0.0
        for segment in segments {
            guard let range = sampleRange(for: segment, revision: revision, meeting: meeting) else { continue }
            let length = range.end - range.start
            if length > longest {
                best = segment
                longest = length
            }
            if longest >= 4 { break }
        }
        return best
    }

    func previewSample(for segment: TimedTranscriptSegment, revision: TranscriptRevision, meeting: Meeting) {
        guard let range = sampleRange(for: segment, revision: revision, meeting: meeting) else { return }
        cancelPreview()
        pendingPreview = range
        playPendingPreview()
    }

    func setRate(_ value: Double) {
        guard state == .ready, Self.availableRates.contains(value) else { return }
        cancelPreview()
        do { try transport.setRate(value); rate = transport.rate; position = transport.position; isPlaying = transport.isPlaying }
        catch { state = .failed }
    }

    func setVolumeBoost(_ value: Double) {
        guard state == .ready, value.isFinite, (0...2).contains(value) else { return }
        do {
            try transport.setVolumeBoost(value)
            volumeBoost = transport.volumeBoost
            position = transport.position
            isPlaying = transport.isPlaying
        } catch { state = .failed }
    }

    func resetPlaybackSettings() {
        setRate(1)
        setVolumeBoost(1)
    }

    func toggle() {
        guard state == .ready else { return }
        cancelPreview()
        if isPlaying {
            transport.pause()
            isPlaying = false
            position = transport.position
            ticker?.cancel()
        } else {
            do { try transport.play(); isPlaying = true; startTicker() }
            catch { state = .failed }
        }
    }

    func seek(_ time: Double) {
        guard state == .ready else { return }
        cancelPreview()
        do {
            try transport.seek(to: time)
            position = transport.position
            isPlaying = transport.isPlaying
            if isPlaying { startTicker() } else { ticker?.cancel() }
        } catch { state = .failed }
    }

    func stop() {
        cancelPreview()
        generation += 1
        ticker?.cancel(); ticker = nil
        waveformTask?.cancel(); waveformTask = nil; waveform = []
        transport.stop()
        isPlaying = false; position = 0; duration = 0; state = .idle; timeline = nil
    }

    func previewTrim(start: Double, end: Double, isStart: Bool, finished: Bool = false) {
        guard state == .ready, start.isFinite, end.isFinite else { return }
        let lower = max(0, start), upper = min(duration, end)
        guard upper > lower else { return }
        pendingPreview = isStart ? AudioRange(start: lower, end: min(upper, lower + 0.5))
                                 : AudioRange(start: max(lower, upper - 0.5), end: upper)
        let now = ContinuousClock.now
        let delay = lastPreview.map { .milliseconds(150) - $0.duration(to: now) } ?? Duration.zero
        if finished || delay <= .zero {
            previewTask?.cancel(); previewTask = nil
            playPendingPreview()
            if finished { lastPreview = nil }
        } else if previewTask == nil {
            previewTask = Task { [weak self] in
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self else { return }
                self.previewTask = nil
                self.playPendingPreview()
            }
        }
    }

    func cancelPreview() {
        previewTask?.cancel(); previewTask = nil
        pendingPreview = nil; lastPreview = nil
        if isPreviewing {
            transport.pause()
            position = transport.position
            isPlaying = false
            ticker?.cancel()
        }
        isPreviewing = false
    }

    private func playPendingPreview() {
        guard state == .ready, let range = pendingPreview else { return }
        pendingPreview = nil
        do {
            try transport.preview(range: range)
            lastPreview = .now
            isPreviewing = true
            position = transport.position
            isPlaying = transport.isPlaying
            startTicker()
        } catch {
            cancelPreview()
            transport.pause()
            isPlaying = false
            state = .failed
        }
    }

    private func startTicker() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.position = self.transport.position
                self.isPlaying = self.transport.isPlaying
                if !self.isPlaying {
                    self.isPreviewing = false
                    return
                }
                if self.position >= self.duration {
                    self.transport.pause()
                    self.isPlaying = false
                    return
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }
}
