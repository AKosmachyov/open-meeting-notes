import AVFoundation
import Foundation

/// Opt-in local investigation. Writes private audio slices/vectors only to the
/// requested temporary output directory; never run against the live app store.
@main struct SavedVoiceRecordingProbe {
    struct Export: Decodable { let meetings: [Meeting]; let savedPeople: SavedPeopleLibrary }
    struct Row: Codable {
        let cluster: Int
        let example: Int
        let duration: Double
        let path: String
        let vector: [Float]
        let matchedPerson: String?
        let topScore: Float?
        let margin: Float?
    }
    static func main() throws {
        guard CommandLine.arguments.count == 5 else { fatalError("export-root meeting-id model-directory output-directory") }
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let output = URL(fileURLWithPath: CommandLine.arguments[4])
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let snapshot = try JSONDecoder().decode(Export.self, from: Data(contentsOf: root.appendingPathComponent("meetings.json")))
        guard let meeting = snapshot.meetings.first(where: { $0.id.uuidString == CommandLine.arguments[2] }),
              let diarization = meeting.diarizationRevisions?.last else { fatalError("meeting or detection missing") }
        let corrections = SpeakerCorrectionPolicy.initial(diarization, transcriptID: meeting.transcriptRevisions.last?.id)
        let loadStart = Date()
        let model = try WeSpeakerRuntime(directory: URL(fileURLWithPath: CommandLine.arguments[3]))
        let loadSeconds = Date().timeIntervalSince(loadStart)
        let space = SpeakerEmbeddingSpace(modelID: "wespeaker-resnet34-coreml", modelVersion: "b358f33f9e268a15aaf4aae0d4e747b82a8499e6", runtimeVersion: "speech-swift-wespeaker-a57702e6", dimension: 256)
        var rows: [Row] = []
        let started = Date()
        var skipped = 0
        var inferenceSeconds = 0.0
        for (cluster, label) in corrections.labels.enumerated() {
            guard let best = try? SpeakerVoiceSamplePlanner.sample(meeting: meeting, diarization: diarization, corrections: corrections, speakerID: label.id) else {
                skipped += 1; continue
            }
            var samples = [best]
            // Separate turns provide a within-cluster consistency probe, not
            // independent ground truth about a person's identity.
            for turn in diarization.turns.filter({ $0.sourceID == label.sourceID && $0.speakerID == label.id }).sorted(by: {
                $0.originalRange.end - $0.originalRange.start > $1.originalRange.end - $1.originalRange.start
            }) {
                guard samples.count < 3 else { break }
                var selected = meeting
                selected.activeRange = turn.originalRange
                guard let next = try? SpeakerVoiceSamplePlanner.sample(meeting: selected, diarization: diarization, corrections: corrections, speakerID: label.id),
                      !samples.contains(where: { min($0.sampleRange.end, next.sampleRange.end) > max($0.sampleRange.start, next.sampleRange.start) }) else { continue }
                samples.append(next)
            }
            for (example, sample) in samples.enumerated() {
                let audio = try LocalModelAudioReader.read(url: root.appendingPathComponent(sample.relativePath), originalRange: sample.chunkRange, range: sample.sampleRange)
                let inferenceStart = Date()
                let vector = try model.embed(samples: audio)
                inferenceSeconds += Date().timeIntervalSince(inferenceStart)
                let path = output.appendingPathComponent("cluster-\(cluster)-\(example).wav")
                let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(audio.count))!
                buffer.frameLength = buffer.frameCapacity
                audio.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: audio.count) }
                let file = try AVAudioFile(forWriting: path, settings: format.settings)
                try file.write(from: buffer)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
                var scores: [UUID: Float] = [:]
                for voice in snapshot.savedPeople.voices where voice.space == space {
                    let score = zip(voice.vector, vector).reduce(Float.zero) { $0 + $1.0 * $1.1 }
                    scores[voice.personID] = max(scores[voice.personID] ?? -1, score)
                }
                let ranked = scores.values.sorted(by: >)
                let matched = try SavedVoiceMatching.match(vector: vector, space: space, library: snapshot.savedPeople)
                rows.append(.init(cluster: cluster, example: example, duration: Double(audio.count) / 16_000, path: path.path,
                    vector: vector, matchedPerson: matched?.name, topScore: ranked.first,
                    margin: ranked.count > 1 ? ranked[0] - ranked[1] : nil))
            }
        }
        let result = output.appendingPathComponent("wespeaker.json")
        try JSONEncoder().encode(rows).write(to: result, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: result.path)
        print("clusters=\(corrections.labels.count) skipped_short_or_overlapping=\(skipped) slices=\(rows.count) matched_best_slices=\(rows.filter { $0.example == 0 && $0.matchedPerson != nil }.count) load_seconds=\(loadSeconds) inference_seconds=\(inferenceSeconds) inference_and_export_seconds=\(Date().timeIntervalSince(started))")
    }
}
