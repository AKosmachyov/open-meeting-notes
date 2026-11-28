import AVFoundation
import Foundation

@main struct LocalModelAudioReaderCheck {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-audio-reader-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for (rate, channels) in [(16_000.0, AVAudioChannelCount(1)), (48_000.0, AVAudioChannelCount(2))] {
            let url = root.appendingPathComponent("\(Int(rate)).caf")
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: channels, interleaved: false)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate))!
            buffer.frameLength = buffer.frameCapacity
            for channel in 0..<Int(channels) {
                for frame in 0..<Int(buffer.frameLength) { buffer.floatChannelData![channel][frame] = 0.25 }
            }
            do {
                let file = try AVAudioFile(forWriting: url, settings: format.settings)
                for _ in 0..<60 { try file.write(from: buffer) }
            }
            // These offsets reproduce subtraction rounding a 30-second slice
            // above the former hard limit, on both native and resampled audio.
            for offset in [0.0, 60.007123, 120.018521, 3_600.007123] {
                let original = AudioRange(start: offset, end: offset + 60)
                for start in [offset, offset + 30] {
                    let samples = try LocalModelAudioReader.read(url: url, originalRange: original,
                                                                range: .init(start: start, end: start + 30))
                    precondition(samples.count == 480_000 && samples.allSatisfy(\.isFinite))
                    let middle = samples.dropFirst(100).dropLast(100)
                    let mean = middle.reduce(0.0) { $0 + Double($1) } / Double(middle.count)
                    precondition(abs(mean - 0.25) < 0.01)
                }
                let roundedEnd = (offset + 60).nextUp
                let tail = try LocalModelAudioReader.read(url: url,
                    originalRange: .init(start: offset, end: roundedEnd),
                    range: .init(start: offset + 60, end: roundedEnd))
                precondition(tail.isEmpty, "Timestamp drift at EOF must not fail the whole recording")
                let subframe = try LocalModelAudioReader.read(url: url, originalRange: original,
                    range: .init(start: offset + 10, end: (offset + 10).nextUp))
                precondition(subframe.isEmpty)
                for invalid in [AudioRange(start: offset, end: offset + 30.001),
                                AudioRange(start: offset - 0.001, end: offset + 1),
                                AudioRange(start: offset + 59, end: offset + 61)] {
                    do {
                        _ = try LocalModelAudioReader.read(url: url, originalRange: original, range: invalid)
                        fatalError("Invalid interval accepted")
                    } catch TranscriptionError.invalidInput {}
                }
            }
        }
        // Retain the existing optional check against a supplied non-sensitive
        // fixture as well as the generated timestamp regression cases above.
        if CommandLine.arguments.count > 1 {
            let url = URL(fileURLWithPath: CommandLine.arguments[1])
            let file = try AVAudioFile(forReading: url)
            let duration = Double(file.length) / file.processingFormat.sampleRate
            precondition(duration > 0 && duration <= 30)
            let range = AudioRange(start: 0, end: duration)
            let samples = try LocalModelAudioReader.read(url: url, originalRange: range, range: range)
            precondition(abs(Double(samples.count) / 16_000 - duration) < 0.02)
            precondition(samples.contains { abs($0) > 0.001 })
        }
        print("Local model audio reader checks passed: offset 30-second slices, resampling, signal, and invalid ranges")
    }
}
