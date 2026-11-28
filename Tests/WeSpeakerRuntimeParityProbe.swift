import AVFoundation
import Foundation
#if canImport(WeSpeakerRuntime)
import WeSpeakerRuntime
#else
import SpeechVAD
#endif
@main struct WeSpeakerRuntimeParityProbe {
    static func main() async throws {
        guard CommandLine.arguments.count == 4 else { fatalError("model-directory manifest output") }
        let modelDirectory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        #if canImport(WeSpeakerRuntime)
        let model = try WeSpeakerRuntime(directory: modelDirectory)
        #else
        let model = try await WeSpeakerModel.fromPretrained(engine: .coreml, cacheDir: modelDirectory, offlineMode: true)
        #endif
        let lines = try String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8).split(separator: "\n")
        var vectors: [[Float]] = []
        for line in lines {
            let fields = line.split(separator: "\t"); guard fields.count == 3 else { fatalError("manifest") }
            let file = try AVAudioFile(forReading: URL(fileURLWithPath: String(fields[2])), commonFormat: .pcmFormatFloat32, interleaved: false)
            guard file.processingFormat.sampleRate == 16_000, file.processingFormat.channelCount == 1,
                  let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(min(file.length, 160_000))) else { fatalError("audio format") }
            try file.read(into: buffer)
            guard let channel = buffer.floatChannelData?[0] else { fatalError("audio data") }
            let audio = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            #if canImport(WeSpeakerRuntime)
            let vector = try model.embed(samples: audio)
            #else
            let vector = model.embed(audio: audio, sampleRate: 16_000)
            #endif
            vectors.append(vector)
        }
        try JSONEncoder().encode(vectors).write(to: URL(fileURLWithPath: CommandLine.arguments[3]), options: .atomic)
        print("vectors=\(vectors.count)")
    }
}
