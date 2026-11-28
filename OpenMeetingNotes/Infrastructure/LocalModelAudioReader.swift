import AVFoundation
import Foundation

/// Reads a bounded interval from one owned recording chunk and converts it to
/// the runtime's mono 16 kHz Float32 input. Original time is kept by the caller.
/// A valid sub-frame interval contains no samples and returns an empty array.
nonisolated enum LocalModelAudioReader {
    static func read(url: URL, originalRange: AudioRange, range: AudioRange) throws -> [Float] {
        guard originalRange.start.isFinite, originalRange.end.isFinite,
              range.start.isFinite, range.end.isFinite, originalRange.start >= 0,
              originalRange.end > originalRange.start, range.start >= originalRange.start,
              range.end <= originalRange.end, range.end > range.start,
              // Compare endpoints just as callers construct bounded slices.
              // Subtracting an offset timestamp can turn exactly 30 seconds
              // into 30.000000000000014 and reject valid recorded audio.
              range.end <= range.start + 30 else { throw TranscriptionError.invalidInput }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let source = file.processingFormat
        let rate = source.sampleRate
        guard rate.isFinite, rate > 0, source.channelCount > 0,
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: target) else { throw TranscriptionError.invalidInput }
        let first = AVAudioFramePosition(((range.start - originalRange.start) * rate).rounded())
        let end = AVAudioFramePosition(((range.end - originalRange.start) * rate).rounded())
        guard first >= 0, end >= first, end <= file.length else { throw TranscriptionError.invalidInput }
        // Chunk timestamps accumulate floating-point drift during capture. A
        // final slice can be a few picoseconds long while both endpoints still
        // address EOF. It contains no frames, rather than invalid audio.
        guard end > first else { return [] }
        file.framePosition = first
        var remaining = end - first
        var samples: [Float] = []
        samples.reserveCapacity(Int((range.end - range.start) * 16_000) + 128)
        var readError: (any Error)?
        var conversionError: NSError?
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 16_384) else { throw TranscriptionError.failed }
        while true {
            try Task.checkCancellation()
            let status = converter.convert(to: output, error: &conversionError) { requested, inputStatus in
                guard remaining > 0 else { inputStatus.pointee = .endOfStream; return nil }
                let count = AVAudioFrameCount(min(remaining, AVAudioFramePosition(min(requested, 16_384))))
                guard count > 0, let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: count) else {
                    readError = TranscriptionError.invalidInput; inputStatus.pointee = .endOfStream; return nil
                }
                do {
                    try file.read(into: input, frameCount: count)
                    guard input.frameLength > 0 else { throw TranscriptionError.invalidInput }
                    remaining -= AVAudioFramePosition(input.frameLength)
                    inputStatus.pointee = .haveData
                    return input
                } catch { readError = error; inputStatus.pointee = .endOfStream; return nil }
            }
            if let readError { throw readError }
            if conversionError != nil || status == .error { throw TranscriptionError.invalidInput }
            if output.frameLength > 0, let channel = output.floatChannelData?[0] {
                samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
            }
            if status == .endOfStream { break }
            if status == .inputRanDry && remaining == 0 { break }
        }
        guard !samples.isEmpty else { throw TranscriptionError.invalidInput }
        return samples
    }
}
