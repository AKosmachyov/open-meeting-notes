import AVFoundation
import Foundation

/// Reads an entire committed chunk in bounded buffers. Metadata alone can
/// describe more frames than a truncated file actually contains.
nonisolated struct MacRecoveryAudioValidator {
    func validate(url: URL?, expectedRange: AudioRange) -> RecoveryChunkAvailability {
        guard let url else { return .missing }
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        guard expectedRange.start.isFinite, expectedRange.end.isFinite,
              expectedRange.start >= 0, expectedRange.end > expectedRange.start else { return .corrupt }
        do {
            let file = try AVAudioFile(forReading: url)
            let format = file.processingFormat
            let expected = expectedRange.end - expectedRange.start
            guard format.sampleRate.isFinite, format.sampleRate > 0, file.length > 0,
                  abs(Double(file.length) / format.sampleRate - expected) <= max(0.01, 2 / format.sampleRate),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else { return .corrupt }
            var remaining = file.length
            while remaining > 0 {
                let frames = AVAudioFrameCount(min(remaining, 4096))
                try file.read(into: buffer, frameCount: frames)
                guard buffer.frameLength == frames else { return .corrupt }
                remaining -= AVAudioFramePosition(buffer.frameLength)
            }
            return .readable
        } catch { return .corrupt }
    }
}
