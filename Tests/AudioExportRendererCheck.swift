import AVFoundation
import Foundation
@main struct AudioExportRendererCheck {
    static func main() async throws {
        guard CommandLine.arguments.count == 2 else { fatalError("tone fixture") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-export-check-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let source1 = UUID(), source2 = UUID(), meetingID = UUID(), folder = root.appendingPathComponent("audio/\(meetingID.uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[1]), to: folder.appendingPathComponent("tone.caf"))
        let path = "\(meetingID.uuidString)/tone.caf"
        let meeting = Meeting(id: meetingID, title: "fixture", createdAt: .now, audio: [
            .init(id: source1, kind: "microphone", chunks: [.init(id: UUID(), relativePath: path, originalRange: .init(start: 0, end: 2))]),
            .init(id: source2, kind: "application", chunks: [.init(id: UUID(), relativePath: path, originalRange: .init(start: 3, end: 5))])], activeRange: .init(start: 1, end: 4))
        let renderer = AudioExportRenderer(repository: LocalMeetingRepository(root: root))
        let result = try await renderer.render(meeting: meeting, original: false) { _ in }
        defer { try? FileManager.default.removeItem(at: result) }
        let file = try AVAudioFile(forReading: result, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard file.length == 144_000, file.processingFormat.sampleRate == 48_000, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else { fatalError("bad output format or duration") }
        try file.read(into: buffer)
        let samples = buffer.floatChannelData![0]
        func rms(_ start: Int, _ end: Int) -> Double {
            sqrt((start..<end).reduce(0.0) { $0 + Double(samples[$1] * samples[$1]) } / Double(end - start))
        }
        let first = rms(9_600, 33_600), silence = rms(57_600, 81_600), last = rms(105_600, 129_600)
        precondition(first > 0.0001 && last > 0.0001 && silence < 0.00005, "audio or gap shifted")
        let microphoneOnly = try await renderer.render(meeting: meeting, original: false, sourceID: source1) { _ in }
        defer { try? FileManager.default.removeItem(at: microphoneOnly) }
        let microphoneFile = try AVAudioFile(forReading: microphoneOnly, commonFormat: .pcmFormatFloat32, interleaved: false)
        let microphoneBuffer = AVAudioPCMBuffer(pcmFormat: microphoneFile.processingFormat, frameCapacity: AVAudioFrameCount(microphoneFile.length))!
        try microphoneFile.read(into: microphoneBuffer)
        let microphoneSamples = microphoneBuffer.floatChannelData![0]
        let micFirst = (9_600..<33_600).reduce(0.0) { $0 + Double(microphoneSamples[$1] * microphoneSamples[$1]) }
        let micLast = (105_600..<129_600).reduce(0.0) { $0 + Double(microphoneSamples[$1] * microphoneSamples[$1]) }
        precondition(microphoneFile.length == file.length && micFirst > 0.0001 && micLast < 0.000001, "A source export must retain its timeline and exclude other sources")
        let manyChunks = (0..<140).map { index in
            AudioChunk(id: UUID(), relativePath: path, originalRange: .init(start: Double(index) * 0.05, end: Double(index + 1) * 0.05))
        }
        let longMeeting = Meeting(id: UUID(), title: "many chunks", createdAt: .now,
                                  audio: [.init(id: source1, kind: "microphone", chunks: manyChunks)])
        let longResult = try await renderer.render(meeting: longMeeting, original: true) { _ in }
        defer { try? FileManager.default.removeItem(at: longResult) }
        let longFile = try AVAudioFile(forReading: longResult, commonFormat: .pcmFormatFloat32, interleaved: false)
        precondition(longFile.length == 336_000, "Many-chunk export must preserve duration")
        longFile.framePosition = 330_000
        let tail = AVAudioPCMBuffer(pcmFormat: longFile.processingFormat, frameCapacity: 4000)!
        try longFile.read(into: tail)
        let tailEnergy = (0..<Int(tail.frameLength)).reduce(0.0) { $0 + Double(tail.floatChannelData![0][$1] * tail.floatChannelData![0][$1]) }
        precondition(tailEnergy > 0.0001, "Later chunks must be rendered")
        var recovered = meeting
        recovered.recordingRecovery = .init(readableChunkIDs: [], unavailable: [.init(sourceID: source1, chunkID: UUID(), range: .init(start: 1, end: 1.5), reason: .missing)], durableEnd: 4)
        do { _ = try await renderer.render(meeting: recovered, original: false) { _ in }; fatalError("recovery gap exported as complete") } catch AudioExportError.missingAudio {}
        let unaffected = try await renderer.render(meeting: recovered, original: false, sourceID: source2) { _ in }
        try FileManager.default.removeItem(at: unaffected)
        do { _ = try await renderer.render(meeting: recovered, original: false, sourceID: source1) { _ in }; fatalError("selected source gap exported as complete") } catch AudioExportError.missingAudio {}
        let exports = FileManager.default.temporaryDirectory.appendingPathComponent("omn-exports-\(UUID())")
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: exports) }
        let published = exports.appendingPathComponent("result.wav")
        try ExportPublisher(root: root).publish(source: result, destination: published)
        try FileManager.default.removeItem(at: folder)
        let independent = try AVAudioFile(forReading: published)
        precondition(independent.length == 144_000)
        do { _ = try await renderer.render(meeting: meeting, original: false) { _ in }; fatalError("missing audio exported") } catch AudioExportError.missingAudio {}
        print("Audio export renderer checks passed: active duration 3s, preserved silent gap")
    }
}
