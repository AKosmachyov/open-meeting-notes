import AVFoundation
import CoreMedia
import Foundation

@main struct AppleSpeechInputSequenceCheck {
    static func main() async throws {
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        let chunks = [AppleSpeechInputSequence.Chunk(url: url, originalRange: AudioRange(start: 2, end: 4), clippedRange: AudioRange(start: 2, end: 4)),
                      AppleSpeechInputSequence.Chunk(url: url, originalRange: AudioRange(start: 7, end: 9), clippedRange: AudioRange(start: 7, end: 9))]
        let unsupported = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        do { _ = try AppleSpeechInputSequence.Reader(chunks: chunks, format: unsupported); fatalError("Float32 output accepted") } catch AppleSpeechInputSequence.Reader.InputError.invalidFormat {}
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false)!
        do { _ = try AppleSpeechInputSequence.Reader(chunks: Array(chunks.reversed()), format: format); fatalError("out-of-order input accepted") } catch AppleSpeechInputSequence.Reader.InputError.invalidChunk {}
        let reader = try AppleSpeechInputSequence.Reader(chunks: chunks, format: format)
        let sequence = AppleSpeechInputSequence(reader: reader)
        var starts: [Double] = []
        for try await input in sequence {
            guard let time = input.bufferStartTime, time.seconds.isFinite else { fatalError("Missing source time") }
            starts.append(time.seconds)
        }
        precondition(starts.count >= 4 && abs(starts[0] - 2) < 0.01 && starts.contains(where: { abs($0 - 7) < 0.01 }), "Chunk timing was not preserved: \(starts)")
        if CommandLine.arguments.count > 2 {
            let speechURL = URL(fileURLWithPath: CommandLine.arguments[2])
            let file = try AVAudioFile(forReading: speechURL)
            let rate = file.processingFormat.sampleRate
            let duration = Double(file.length) / rate
            let speechChunk = AppleSpeechInputSequence.Chunk(url: speechURL, originalRange: AudioRange(start: 0, end: duration), clippedRange: AudioRange(start: 0, end: duration))
            let speechReader = try AppleSpeechInputSequence.Reader(chunks: [speechChunk], format: format)
            var last = 0.0
            for try await input in AppleSpeechInputSequence(reader: speechReader) {
                last = max(last, input.bufferStartTime?.seconds ?? 0)
            }
            precondition(last > duration - 1, "A partial decoder read lost the audio tail")
        }
        print("Apple Speech input sequence checks passed")
    }
}
