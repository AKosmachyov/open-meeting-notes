import AudioCommon
import Darwin
import Foundation
import SpeechVAD

@main struct WeSpeakerEmbeddingProbe {
    static func main() async throws {
        guard CommandLine.arguments.count == 2 else { throw ProbeError.invalidInput }
        let lines = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8).split(separator: "\n")
        let rows = try lines.map { line -> (String, String, URL) in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 3 else { throw ProbeError.invalidInput }
            return (fields[0], fields[1], URL(fileURLWithPath: fields[2]))
        }
        let start = Date()
        let model = try await WeSpeakerModel.fromPretrained(engine: .coreml)
        let load = Date().timeIntervalSince(start)
        var outputs: [(String, String, [Float])] = []
        var elapsed = 0.0
        for (speaker, chapter, url) in rows {
            let audio = try AudioFileLoader.load(url: url, targetSampleRate: 16_000)
            guard audio.count >= 32_000 else { throw ProbeError.invalidInput }
            // Bound inputs to ten seconds; do not exceed the Core ML shape.
            let samples = Array(audio.prefix(160_000))
            let t = Date(); let vector = model.embed(audio: samples, sampleRate: 16_000); elapsed += Date().timeIntervalSince(t)
            guard vector.count == 256, vector.allSatisfy(\.isFinite), vector.reduce(0, { $0 + $1 * $1 }) > 0.99 else { throw ProbeError.invalidOutput }
            outputs.append((speaker, chapter, vector))
        }
        var same: [Float] = [], different: [Float] = []
        for a in outputs.indices {
            for b in outputs.indices where b > a {
                let score = WeSpeakerModel.cosineSimilarity(outputs[a].2, outputs[b].2)
                if outputs[a].0 == outputs[b].0 {
                    if outputs[a].1 != outputs[b].1 { same.append(score) }
                } else { different.append(score) }
            }
        }
        guard !same.isEmpty, !different.isEmpty else { throw ProbeError.invalidInput }
        var usage = rusage(); _ = getrusage(RUSAGE_SELF, &usage)
        func mean(_ values: [Float]) -> Float { values.reduce(0, +) / Float(values.count) }
        print("files=\(outputs.count) speakers=\(Set(outputs.map { $0.0 }).count) same_cross_chapter_pairs=\(same.count) different_pairs=\(different.count)")
        print("same_mean=\(mean(same)) same_min=\(same.min()!) different_mean=\(mean(different)) different_max=\(different.max()!)")
        print("load_seconds=\(load) total_embed_seconds=\(elapsed) peak_process_rss_bytes=\(usage.ru_maxrss)")
    }
    enum ProbeError: Error { case invalidInput, invalidOutput }
}
