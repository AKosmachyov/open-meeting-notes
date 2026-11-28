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
            let request = FileTranscriptionRequest(inputRevisionID: revision, chunks: [TranscriptionAudioChunk(relativePath: "\(id.uuidString)/sample.aiff", sourceID: source, originalRange: AudioRange(start: 0, end: duration))], activeRange: nil, options: TranscriptionOptions(languageHints: ["en-US"], requireLanguageRestriction: false))
            try await AppleSpeechAssets().install(localeIdentifier: "en-US", mode: .live)
            let live = AppleSpeechLiveTranscriber()
            let session = try await live.start(LiveTranscriptionRequest(inputRevisionID: revision, options: TranscriptionOptions(languageHints: ["en-US"], requireLanguageRestriction: false)))
            let collector = Task { () throws -> [TimedTranscriptSegment] in var items: [TimedTranscriptSegment] = []; for try await item in session.results { items.append(item) }; return items }
            file.framePosition = 0
            while file.framePosition < file.length {
                let first = file.framePosition
                let count = AVAudioFrameCount(min(file.length - first, AVAudioFramePosition(file.processingFormat.sampleRate)))
                let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count)!
                try file.read(into: buffer, frameCount: count)
                guard buffer.frameLength > 0, let samples = buffer.floatChannelData?[0] else { throw TranscriptionError.invalidInput }
                let data = Data(bytes: samples, count: Int(buffer.frameLength) * MemoryLayout<Float>.size)
                try await session.append(RecordingAudioBlock(sourceID: source, start: Double(first) / file.processingFormat.sampleRate, sampleRate: file.processingFormat.sampleRate, channels: 1, samples: data))
            }
            try await session.finish()
            let liveResults = try await collector.value
            let liveText = liveResults.filter(\.isFinal).map(\.text).joined(separator: " ").lowercased()
            guard liveResults.contains(where: { $0.isFinal && $0.sourceID == source }) && (liveText.contains("test") || liveText.contains("meeting")) else { result = "Synthetic live check produced unexpected output"; return }
            let cancelled = try await live.start(LiveTranscriptionRequest(inputRevisionID: revision, options: TranscriptionOptions(languageHints: ["en-US"], requireLanguageRestriction: false)))
            await cancelled.cancel()
            do { for try await _ in cancelled.results {}; result = "Cancellation was not reported"; return }
            catch TranscriptionError.cancelled {}
            let output = try await AppleSpeechFileTranscriber(repository: LocalMeetingRepository(root: root)).transcribe(request) { _ in }
            let text = output.segments.map(\.text).joined(separator: " ").lowercased()
            result = output.inputRevisionID == revision && output.segments.allSatisfy({ $0.sourceID == source }) && (text.contains("test") || text.contains("meeting")) ? "Synthetic Apple Speech file and live checks passed" : "Synthetic Apple Speech check produced unexpected output"
        } catch { result = "Apple Speech check failed: \(error)" }
    }
}
