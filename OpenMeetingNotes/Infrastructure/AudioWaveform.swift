import AVFoundation
import Foundation

/// Scans the active playback timeline in bounded buffers. Missing chunks stay
/// silent and brief sounds are retained even in long recordings.
nonisolated struct AudioWaveform {
    let repository: LocalMeetingRepository
    private static let bucketCount = 160

    func samples(for plan: PlaybackPlan) async -> [Float] {
        var peaks = [Float](repeating: 0, count: Self.bucketCount)
        guard plan.timeline.duration > 0 else { return peaks }
        for segment in plan.segments {
            guard !Task.isCancelled else { return [] }
            guard let url = try? await repository.audioURL(for: segment.relativePath) else { continue }
            let duration = plan.timeline.duration
            let task = Task.detached(priority: .utility) {
                Self.sample(url: url, segment: segment, timelineDuration: duration)
            }
            let values = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            for (index, peak) in values { peaks[index] = max(peaks[index], peak) }
        }
        return peaks
    }

    private static func sample(url: URL, segment: PlaybackPlan.Segment, timelineDuration: Double) -> [(Int, Float)] {
        guard let file = try? AVAudioFile(forReading: url), file.processingFormat.sampleRate > 0 else { return [] }
        let sampleRate = file.processingFormat.sampleRate
        let first = max(0, Int((segment.start / timelineDuration * Double(bucketCount)).rounded(.down)))
        let last = min(bucketCount - 1, Int(((segment.start + segment.duration) / timelineDuration * Double(bucketCount)).rounded(.up)) - 1)
        guard first <= last else { return [] }
        var result: [(Int, Float)] = []
        for index in first...last {
            guard !Task.isCancelled else { return [] }
            let bucketStart = Double(index) * timelineDuration / Double(bucketCount)
            let bucketEnd = Double(index + 1) * timelineDuration / Double(bucketCount)
            let start = max(segment.start, bucketStart), end = min(segment.start + segment.duration, bucketEnd)
            guard end > start else { continue }
            let sourceStart = segment.sourceOffset + start - segment.start
            let sourceEnd = segment.sourceOffset + end - segment.start
            guard sourceStart.isFinite, sourceEnd.isFinite, sourceStart >= 0,
                  sourceStart < Double(file.length) / sampleRate else { continue }
            let firstFrame = AVAudioFramePosition((sourceStart * sampleRate).rounded(.up))
            let lastFrame = AVAudioFramePosition(min(Double(file.length), (sourceEnd * sampleRate).rounded(.up)))
            guard firstFrame < lastFrame,
                  let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096) else { continue }
            file.framePosition = firstFrame
            var peak: Float = 0
            while file.framePosition < lastFrame {
                guard !Task.isCancelled else { return [] }
                let count = AVAudioFrameCount(min(4096, lastFrame - file.framePosition))
                do { try file.read(into: buffer, frameCount: count) } catch { break }
                guard buffer.frameLength > 0, let channels = buffer.floatChannelData else { break }
                for channel in 0..<Int(buffer.format.channelCount) {
                    for frame in 0..<Int(buffer.frameLength) { peak = max(peak, abs(channels[channel][frame])) }
                }
            }
            result.append((index, min(peak, 1)))
        }
        return result
    }
}
