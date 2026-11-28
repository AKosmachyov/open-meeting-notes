import Foundation

@main struct LiveSpeakerAudioConverterCheck {
    static func main() throws {
        let source = UUID()
        func blocks(rate: Int, channels: Int, seconds: Int) -> [RecordingAudioBlock] {
            let frames = rate / 10
            let data = [Float](repeating: 0.25, count: frames * channels).withUnsafeBytes { Data($0) }
            return (0..<(seconds * 10)).map { index in
                RecordingAudioBlock(sourceID: source, start: Double(index) / 10, sampleRate: Double(rate), channels: UInt32(channels), samples: data)
            }
        }
        for (rate, channels) in [(16_000, 1), (48_000, 2), (44_100, 2)] {
            let samples = try LiveSpeakerAudioConverter.convert(blocks(rate: rate, channels: channels, seconds: 2))
            precondition(abs(samples.count - 32_000) <= 32, "Conversion must retain the duration")
            let middle = samples.dropFirst(100).dropLast(100)
            let mean = middle.reduce(0.0) { $0 + Double(abs($1)) } / Double(middle.count)
            precondition(mean > 0.15 && mean < 0.4, "Downmix must retain the signal")
        }
        print("Live speaker audio conversion checks passed")
    }
}
