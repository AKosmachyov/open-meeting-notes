import AVFoundation
import Foundation

/// Renders the selected timeline to a private temporary WAV. The caller owns
/// publishing and must remove the temporary file after success or failure.
actor AudioExportRenderer {
    private struct Key: Hashable { let source: UUID; let sampleRate: Double; let channels: UInt32 }
    private let repository: LocalMeetingRepository
    init(repository: LocalMeetingRepository) { self.repository = repository }
    func render(meeting: Meeting, original: Bool, sourceID: UUID? = nil, progress: @escaping @Sendable (Double) async -> Void) async throws -> URL {
        var selected = meeting
        if original { selected.activeRange = nil }
        let plan = try PlaybackPlan(meeting: selected, sourceID: sourceID)
        guard !(meeting.recordingRecovery?.unavailable ?? []).contains(where: { (sourceID == nil || $0.sourceID == sourceID) && plan.timeline.intersection($0.range) != nil }),
              !(meeting.pendingRecordingChunks ?? []).contains(where: { (sourceID == nil || $0.sourceID == sourceID) && plan.timeline.intersection($0.chunk.originalRange) != nil }) else { throw AudioExportError.missingAudio }
        let sampleRate = 48_000.0
        guard plan.timeline.duration.isFinite, plan.timeline.duration > 0,
              plan.timeline.duration <= Double(UInt32.max - 4096) / (sampleRate * 4) else { throw AudioExportError.tooLarge }
        let engine = AVAudioEngine()
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false) else { throw AudioExportError.invalidFormat }
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        var nodes: [Key: AVAudioPlayerNode] = [:]
        var inputs: [(segment: PlaybackPlan.Segment, url: URL, key: Key)] = []
        for segment in plan.segments {
            try Task.checkCancellation()
            guard let url = try await repository.audioURL(for: segment.relativePath),
                  let file = try? AVAudioFile(forReading: url) else { throw AudioExportError.missingAudio }
            let input = file.processingFormat, rate = input.sampleRate
            guard rate.isFinite, rate > 0, input.channelCount > 0, input.channelCount <= 2,
                  Double(file.length) / rate + 0.001 >= segment.sourceOffset + segment.duration else { throw AudioExportError.missingAudio }
            let key = Key(source: segment.sourceID, sampleRate: rate, channels: input.channelCount)
            if nodes[key] == nil {
                guard nodes.count < 128 else { throw AudioExportError.invalidFormat }
                let created = AVAudioPlayerNode(); engine.attach(created)
                try engine.connectNode(created, to: engine.mainMixerNode, format: input)
                nodes[key] = created
            }
            let first = AVAudioFramePosition((segment.sourceOffset * rate).rounded())
            let frames = AVAudioFramePosition((segment.duration * rate).rounded())
            guard first >= 0, frames > 0, first + frames <= file.length, frames <= AVAudioFramePosition(UInt32.max) else { throw AudioExportError.missingAudio }
            inputs.append((segment, url, key))
        }
        guard !inputs.isEmpty else { throw AudioExportError.missingAudio }
        let sources = Set(plan.segments.map(\.sourceID)).count
        engine.mainMixerNode.outputVolume = 1 / Float(max(1, sources))
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("omn-audio-export-\(UUID().uuidString).wav")
        do {
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
            let output = try AVAudioFile(forWriting: temporary, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: engine.manualRenderingMaximumFrameCount) else { throw AudioExportError.invalidFormat }
            // Keep only segments intersecting the next render block open. The
            // player retains scheduled files until their audio has rendered.
            var nextInput = 0
            var openFiles: [(end: Double, file: AVAudioFile)] = []
            try engine.start(); for player in nodes.values { try player.playAudio() }
            defer { engine.stop() }
            let total = AVAudioFramePosition((plan.timeline.duration * sampleRate).rounded())
            var retries = 0
            while engine.manualRenderingSampleTime < total {
                try Task.checkCancellation()
                let remaining = total - engine.manualRenderingSampleTime
                let frames = AVAudioFrameCount(min(remaining, AVAudioFramePosition(buffer.frameCapacity)))
                let blockEnd = Double(engine.manualRenderingSampleTime + AVAudioFramePosition(frames)) / sampleRate
                while nextInput < inputs.count && inputs[nextInput].segment.start < blockEnd {
                    let input = inputs[nextInput], segment = input.segment
                    let file = try AVAudioFile(forReading: input.url)
                    let rate = file.processingFormat.sampleRate
                    let first = AVAudioFramePosition((segment.sourceOffset * rate).rounded())
                    let count = AVAudioFramePosition((segment.duration * rate).rounded())
                    guard let player = nodes[input.key], file.processingFormat.sampleRate == input.key.sampleRate,
                          file.processingFormat.channelCount == input.key.channels,
                          first >= 0, count > 0, first + count <= file.length,
                          count <= AVAudioFramePosition(UInt32.max) else { throw AudioExportError.missingAudio }
                    let at = AVAudioTime(sampleTime: AVAudioFramePosition((segment.start * rate).rounded()), atRate: rate)
                    Self.schedule(player, file: file, start: first, frames: AVAudioFrameCount(count), at: at)
                    openFiles.append((segment.start + segment.duration, file))
                    nextInput += 1
                }
                let status = try engine.renderOffline(frames, to: buffer)
                switch status {
                case .success:
                    guard buffer.frameLength > 0 else { throw AudioExportError.renderFailed }
                    guard let channels = buffer.floatChannelData else { throw AudioExportError.invalidFormat }
                    for channel in 0..<Int(buffer.format.channelCount) {
                        guard UnsafeBufferPointer(start: channels[channel], count: Int(buffer.frameLength)).allSatisfy({ $0.isFinite && abs($0) <= 1 }) else { throw AudioExportError.signalOutOfRange }
                    }
                    try output.write(from: buffer); retries = 0
                    let rendered = Double(engine.manualRenderingSampleTime) / sampleRate
                    openFiles.removeAll { $0.end <= rendered }
                    await progress(Double(engine.manualRenderingSampleTime) / Double(total))
                case .cannotDoInCurrentContext, .insufficientDataFromInputNode:
                    retries += 1; if retries > 100 { throw AudioExportError.renderFailed }
                case .error: throw AudioExportError.renderFailed
                @unknown default: throw AudioExportError.renderFailed
                }
            }
            return temporary
        } catch { try? FileManager.default.removeItem(at: temporary); throw error }
    }
    /// Queue all segments before rendering; awaiting the async completion
    /// overload here would wait for playback that has not started yet.
    private nonisolated static func schedule(_ player: AVAudioPlayerNode, file: AVAudioFile,
                                             start: AVAudioFramePosition, frames: AVAudioFrameCount, at: AVAudioTime) {
        player.scheduleSegment(file, startingFrame: start, frameCount: frames, at: at, completionHandler: nil)
    }
}
