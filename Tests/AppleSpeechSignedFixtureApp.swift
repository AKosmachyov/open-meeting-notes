import AVFoundation
import SwiftUI
@main struct MyApp: App {
    @State private var result = "Running Apple Speech check"
    var body: some Scene { WindowGroup("Apple Speech Check") { Text(result).frame(width: 520, height: 180).task { await run() } } }
    @MainActor func run() async {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("OMN-T015-UI-Fixture")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            try await AppleSpeechAssets().install(localeIdentifier: "en-US")
            guard let fixture = Bundle.main.url(forResource: "OMNSyntheticSpeechFixture", withExtension: "aiff") else { result = "Fixture unavailable"; return }
            let id = UUID(), source = UUID(), revision = UUID(), folder = root.appendingPathComponent("audio/\(id.uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let copy = folder.appendingPathComponent("sample.aiff")
            try FileManager.default.copyItem(at: fixture, to: copy)
            let file = try AVAudioFile(forReading: copy)
            let duration = Double(file.length) / file.processingFormat.sampleRate
            let splitFrame = file.length / 2
            let rate = file.processingFormat.sampleRate
            let split = Double(splitFrame) / rate
            var chunks: [TranscriptionAudioChunk] = []
            for (index, interval) in [(0, 0..<splitFrame), (1, splitFrame..<file.length)] {
                file.framePosition = interval.lowerBound
                let count = AVAudioFrameCount(interval.count)
                let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count)!
                try file.read(into: buffer, frameCount: count)
                let url = folder.appendingPathComponent("part\(index).caf")
                do { let writer = try AVAudioFile(forWriting: url, settings: file.processingFormat.settings); try writer.write(from: buffer) }
                let range = AudioRange(start: index == 0 ? 0 : split, end: index == 0 ? split : duration)
                chunks.append(TranscriptionAudioChunk(relativePath: "\(id.uuidString)/part\(index).caf", sourceID: source, originalRange: range))
            }
            let otherSource = UUID()
            chunks.append(TranscriptionAudioChunk(relativePath: "\(id.uuidString)/sample.aiff", sourceID: otherSource, originalRange: AudioRange(start: 0, end: duration)))
            let request = FileTranscriptionRequest(inputRevisionID: revision, chunks: chunks, activeRange: nil, options: TranscriptionOptions(languageHints: ["en-US"], requireLanguageRestriction: false))
            let output = try await AppleSpeechFileTranscriber(repository: LocalMeetingRepository(root: root)).transcribe(request) { _ in }
            let text = output.segments.map(\.text).joined(separator: " ").lowercased()
            result = output.inputRevisionID == revision && Set(output.segments.compactMap(\.sourceID)) == Set([source, otherSource]) && output.segments.allSatisfy({ $0.originalRange.map { $0.start >= 0 && $0.end <= duration + 0.1 } ?? false }) && (text.contains("test") || text.contains("meeting")) ? "Synthetic Apple Speech check passed" : "Synthetic Apple Speech check produced unexpected output"
        } catch { result = "Apple Speech check failed: \(error)" }
    }
}
