import AVFoundation
import Foundation
#if canImport(Community1Runtime)
import Community1Runtime
#else
import SpeechVAD
#endif

struct ProbeSegment: Codable {
    let start: Float
    let end: Float
    let speaker: Int
}
@main struct Community1RuntimeParityProbe {
    static func main() throws {
        guard CommandLine.arguments.count == 4 else { throw ProbeError.invalidInput }
        let modelURL = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let audioURL = URL(fileURLWithPath: CommandLine.arguments[2])
        let destination = URL(fileURLWithPath: CommandLine.arguments[3])
        let file = try AVAudioFile(forReading: audioURL, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard file.processingFormat.sampleRate == 16_000, file.processingFormat.channelCount == 1,
              file.length > 0, file.length <= AVAudioFramePosition(UInt32.max),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else { throw ProbeError.invalidInput }
        try file.read(into: buffer)
        guard buffer.frameLength == file.length, let channel = buffer.floatChannelData?[0] else { throw ProbeError.invalidInput }
        let audio = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        let pipeline = try Community1DiarizationPipeline.fromLocal(directory: modelURL)
        let result = try pipeline.diarize(audio: audio, sampleRate: 16_000)
        let output = result.segments.map { ProbeSegment(start: $0.startTime, end: $0.endTime, speaker: $0.speakerId) }
        try JSONEncoder().encode(output).write(to: destination, options: .atomic)
        print("segments=\(output.count) speakers=\(result.numSpeakers)")
    }
    enum ProbeError: Error { case invalidInput }
}
