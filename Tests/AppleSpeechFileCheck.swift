import AVFoundation
import Foundation

@main struct AppleSpeechFileCheck {
    static func main() async throws {
        let input = URL(fileURLWithPath: CommandLine.arguments[1])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-speech-fixture-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), source = UUID(), revision = UUID()
        let folder = root.appendingPathComponent("audio/\(id.uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent("sample.aiff")
        try FileManager.default.copyItem(at: input, to: copy)
        let file = try AVAudioFile(forReading: copy)
        let duration = Double(file.length) / file.processingFormat.sampleRate
        let request = FileTranscriptionRequest(inputRevisionID: revision,
            chunks: [TranscriptionAudioChunk(relativePath: "\(id.uuidString)/sample.aiff", sourceID: source, originalRange: AudioRange(start: 0, end: duration))],
            activeRange: nil, options: TranscriptionOptions(languageHints: ["en-US"], requireLanguageRestriction: false))
        let transcriber = AppleSpeechFileTranscriber(repository: LocalMeetingRepository(root: root))
        let output = try await transcriber.transcribe(request) { _ in }
        precondition(output.inputRevisionID == revision && !output.segments.isEmpty)
        precondition(output.segments.allSatisfy { $0.sourceID == source })
        let text = output.segments.map(\.text).joined(separator: " ").lowercased()
        precondition(text.contains("test") || text.contains("meeting"), "Synthetic fixture did not produce expected words")
        print("Apple Speech synthetic file check passed; segments: \(output.segments.count)")
    }
}
