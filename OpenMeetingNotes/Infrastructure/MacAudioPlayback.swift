import AVFoundation
import AudioToolbox
import Darwin
import Foundation

/// Schedules each saved chunk at its recorded offset. Unreadable chunks are
/// reported and left silent; they do not change the positions of later chunks.
@MainActor final class MacAudioPlayback: AudioPlaybackTransport {
    enum PlaybackError: Error { case noReadableAudio, invalidPosition, invalidFormat }
    private struct LoadedSegment {
        let segment: PlaybackPlan.Segment
        let url: URL
    }
    private let repository: LocalMeetingRepository
    private let engine = AVAudioEngine()
    private let outputProcessing = PlaybackOutputProcessing()
    private var players: [UUID: AVAudioPlayerNode] = [:]
    private var pitches: [UUID: AVAudioUnitTimePitch] = [:]
    private var loaded: [LoadedSegment] = []
    private var scheduledFiles: [(end: Double, file: AVAudioFile)] = []
    private var nextSegment = 0
    private var schedulingTask: Task<Void, Never>?
    private var startOffset = 0.0
    private var savedPosition = 0.0
    private var preparationGeneration = 0
    private var previewGeneration = 0
    private var previewEnd: Double?
    private var previewClock: AVAudioPlayerNode?
    private(set) var duration = 0.0
    private(set) var unavailableChunkCount = 0
    private(set) var isPlaying = false
    private(set) var rate = 1.0
    private(set) var volumeBoost = 1.0

    init(repository: LocalMeetingRepository) {
        self.repository = repository
        outputProcessing.attach(to: engine)
    }

    var position: Double {
        guard isPlaying, let player = previewEnd == nil ? players.values.first : previewClock, let render = player.lastRenderTime,
              let time = player.playerTime(forNodeTime: render), time.sampleRate > 0 else { return savedPosition }
        return min(previewEnd ?? duration, max(0, startOffset + Double(time.sampleTime) / time.sampleRate))
    }

    func prepare(plan: PlaybackPlan) async throws {
        stop()
        let generation = preparationGeneration
        duration = plan.timeline.duration
        unavailableChunkCount = 0
        for segment in plan.segments {
            do {
                let resolved = try await repository.audioURL(for: segment.relativePath)
                guard generation == preparationGeneration else { throw CancellationError() }
                guard let url = resolved else { unavailableChunkCount += 1; continue }
                let file = try AVAudioFile(forReading: url)
                let rate = file.processingFormat.sampleRate
                guard rate.isFinite, rate > 0,
                      Double(file.length) / rate + 0.001 >= segment.sourceOffset + segment.duration else {
                    unavailableChunkCount += 1; continue
                }
                loaded.append(LoadedSegment(segment: segment, url: url))
            } catch is CancellationError { throw CancellationError() }
            catch {
                guard generation == preparationGeneration else { throw CancellationError() }
                let nsError = error as NSError
                if (nsError.domain == NSOSStatusErrorDomain && nsError.code == -42) ||
                    (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(EMFILE)) {
                    stop()
                    throw PlaybackPreparationError.tooManyOpenFiles
                }
                unavailableChunkCount += 1
            }
        }
        guard !loaded.isEmpty else { throw PlaybackError.noReadableAudio }
        try outputProcessing.connect(to: engine)
        for sourceID in Set(loaded.map { $0.segment.sourceID }) {
            let player = AVAudioPlayerNode()
            let pitch = AVAudioUnitTimePitch(); pitch.rate = Float(rate)
            engine.attach(player)
            engine.attach(pitch)
            players[sourceID] = player
            pitches[sourceID] = pitch
            do {
                try engine.connectNode(player, to: pitch, format: nil)
                try engine.connectNode(pitch, to: engine.mainMixerNode, format: nil)
            }
            catch { stop(); throw error }
        }
    }

    func play() throws {
        guard !loaded.isEmpty else { throw PlaybackError.noReadableAudio }
        if previewEnd != nil { pause() }
        if isPlaying { return }
        if savedPosition >= duration { savedPosition = 0 }
        try schedule(from: savedPosition)
        try engine.start()
        let startTime = AVAudioTime(hostTime: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.1))
        do { for player in players.values { try player.playAudio(at: startTime) } }
        catch {
            for player in players.values { player.stop() }
            engine.stop()
            throw error
        }
        isPlaying = true
        schedulingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled, let self, self.isPlaying else { return }
                do { try self.scheduleUpcoming() }
                catch { self.pause(); return }
            }
        }
    }

    func pause() {
        if isPlaying { savedPosition = position }
        previewGeneration += 1
        previewClock?.stop()
        previewEnd = nil
        schedulingTask?.cancel(); schedulingTask = nil
        for player in players.values { player.stop() }
        scheduledFiles.removeAll()
        engine.pause()
        // Clear time-stretch state for the next schedule without resetting the
        // output audio unit (which can wait on Core Audio's lower-QoS threads).
        for pitch in pitches.values {
            pitch.reset()
            pitch.rate = Float(rate)
        }
        isPlaying = false
    }

    func preview(range: AudioRange) throws {
        guard range.start.isFinite, range.end.isFinite, range.start >= 0,
              range.end <= duration, range.end > range.start, range.end - range.start <= 4.001 else {
            throw PlaybackError.invalidPosition
        }
        guard !loaded.isEmpty else { throw PlaybackError.noReadableAudio }
        pause()
        let token = previewGeneration
        previewEnd = range.end
        savedPosition = range.start
        do {
            for pitch in pitches.values { pitch.rate = 1 }
            if previewClock == nil {
                let clock = AVAudioPlayerNode()
                engine.attach(clock)
                try engine.connectNode(clock, to: engine.mainMixerNode, format: nil)
                previewClock = clock
            }
            guard let clock = previewClock else { throw PlaybackError.invalidFormat }
            let format = clock.outputFormat(forBus: 0)
            let frames = AVAudioFrameCount(((range.end - range.start) * format.sampleRate).rounded(.up))
            guard frames > 0, let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
                throw PlaybackError.invalidFormat
            }
            silence.frameLength = frames
            for buffer in UnsafeMutableAudioBufferListPointer(silence.mutableAudioBufferList) {
                if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            }
            try schedule(from: range.start)
            // A silent clock completes even when the requested interval contains a gap.
            clock.scheduleBuffer(silence, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.previewGeneration == token else { return }
                    self.pause()
                    self.savedPosition = range.end
                }
            }
            try engine.start()
            let start = AVAudioTime(hostTime: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.01))
            for player in players.values { try player.playAudio(at: start) }
            try clock.playAudio(at: start)
            isPlaying = true
        } catch {
            pause()
            throw error
        }
    }

    func seek(to position: Double) throws {
        guard position.isFinite, (0...duration).contains(position) else { throw PlaybackError.invalidPosition }
        let wasPlaying = isPlaying
        pause()
        savedPosition = position
        if wasPlaying && position < duration { try play() }
    }

    func setRate(_ rate: Double) throws {
        guard [0.75, 1, 1.25, 1.5, 2].contains(rate) else { throw PlaybackRateError.unsupported }
        self.rate = rate
        // Update the time-stretch units in place so their source clocks and
        // scheduled chunks keep advancing without a pause or seek.
        if previewEnd == nil {
            for pitch in pitches.values { pitch.rate = Float(rate) }
        }
    }

    func setVolumeBoost(_ value: Double) throws {
        guard value.isFinite, (0...2).contains(value) else { throw PlaybackError.invalidPosition }
        // Change only realtime gain. No rescheduling, file writes, or timeline changes.
        outputProcessing.setVolumeBoost(value)
        volumeBoost = value
    }

    func stop() {
        preparationGeneration += 1
        pause()
        schedulingTask?.cancel(); schedulingTask = nil
        for player in players.values { player.stop() }
        engine.stop()
        for player in players.values { engine.detach(player) }
        for pitch in pitches.values { engine.detach(pitch) }
        if let previewClock { engine.detach(previewClock) }
        previewClock = nil
        players.removeAll()
        pitches.removeAll()
        isPlaying = false
        savedPosition = 0
        startOffset = 0
        loaded.removeAll()
        scheduledFiles.removeAll()
        nextSegment = 0
        duration = 0
        unavailableChunkCount = 0
    }

    private func schedule(from offset: Double) throws {
        for player in players.values { player.stop() }
        startOffset = offset
        scheduledFiles.removeAll()
        nextSegment = 0
        while nextSegment < loaded.count && loaded[nextSegment].segment.start + loaded[nextSegment].segment.duration <= offset {
            nextSegment += 1
        }
        try scheduleUpcoming(at: offset)
    }

    private func scheduleUpcoming(at position: Double? = nil) throws {
        let now = position ?? self.position
        scheduledFiles.removeAll { $0.end + 1 < now }
        let horizon = min(previewEnd ?? duration, now + 5 * max(1, rate))
        while nextSegment < loaded.count && loaded[nextSegment].segment.start < horizon {
            let item = loaded[nextSegment]
            nextSegment += 1
            let segment = item.segment
            guard let player = players[segment.sourceID] else { throw PlaybackError.invalidFormat }
            let outputRate = player.outputFormat(forBus: 0).sampleRate
            guard outputRate.isFinite, outputRate > 0 else { throw PlaybackError.invalidFormat }
            let end = min(previewEnd ?? duration, segment.start + segment.duration)
            guard end > startOffset else { continue }
            let overlap = max(segment.start, startOffset)
            let sourceTime = segment.sourceOffset + overlap - segment.start
            let file = try AVAudioFile(forReading: item.url)
            let sampleRate = file.processingFormat.sampleRate
            let first = AVAudioFramePosition((sourceTime * sampleRate).rounded())
            let count = AVAudioFramePosition(((end - overlap) * sampleRate).rounded())
            guard first >= 0, count > 0, first < file.length else { continue }
            let usable = min(count, file.length - first)
            guard usable <= AVAudioFramePosition(UInt32.max) else { throw PlaybackError.invalidFormat }
            let scheduled = AVAudioTime(sampleTime: AVAudioFramePosition(((overlap - startOffset) * outputRate).rounded()), atRate: outputRate)
            player.scheduleSegment(file, startingFrame: first, frameCount: AVAudioFrameCount(usable), at: scheduled)
            scheduledFiles.append((end, file))
        }
    }
}

/// Playback-only processing, after all sources are mixed so overlapping sources
/// and boosted peaks are limited together. Export never uses this graph.
@MainActor final class PlaybackOutputProcessing {
    private let gain = AVAudioUnitEQ(numberOfBands: 0)
    private let limiter = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_PeakLimiter,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))

    func attach(to engine: AVAudioEngine) {
        engine.attach(gain)
        engine.attach(limiter)
    }

    func connect(to engine: AVAudioEngine) throws {
        try engine.connectNode(engine.mainMixerNode, to: gain, format: nil)
        try engine.connectNode(gain, to: limiter, format: nil)
        try engine.connectNode(limiter, to: engine.outputNode, format: nil)
    }

    func setVolumeBoost(_ value: Double) {
        // EQ gain is in decibels; zero is muted at the mixer for exact silence.
        gain.globalGain = value > 0 ? Float(20 * log10(value)) : -96
        gain.engine?.mainMixerNode.outputVolume = value == 0 ? 0 : 1
    }
}
