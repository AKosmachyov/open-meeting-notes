import AppKit
import AVFoundation
import OSLog
import SpeechVAD
import SwiftUI

@MainActor final class SpeakerSandboxDelegate: NSObject, NSApplicationDelegate {
    let log = Logger(subsystem: "dev.openmeetingnotes.fixture", category: "speaker-sandbox")
    func applicationDidFinishLaunching(_ notification: Notification) { Task { await check(); NSApp.terminate(nil) } }
    func check() async {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("omn-community1-sandbox")
        defer { try? FileManager.default.removeItem(at: cache) }
        do {
            unsetenv("HF_TOKEN"); unsetenv("HUGGING_FACE_HUB_TOKEN")
            guard let sample = Bundle.main.url(forResource: "omn-speaker-synthetic", withExtension: "wav") else { throw ProbeError.invalid }
            let file = try AVAudioFile(forReading: sample, commonFormat: .pcmFormatFloat32, interleaved: false)
            guard file.processingFormat.sampleRate == 16000, file.processingFormat.channelCount == 1,
                  let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else { throw ProbeError.invalid }
            try file.read(into: buffer)
            guard let data = buffer.floatChannelData?[0] else { throw ProbeError.invalid }
            let samples = Array(UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
            let model = try await Community1DiarizationPipeline.fromPretrained(cacheDir: cache)
            let result = try model.diarize(audio: samples, sampleRate: 16000)
            guard !result.segments.isEmpty else { throw ProbeError.invalid }
            let embeddingCache = FileManager.default.temporaryDirectory.appendingPathComponent("omn-wespeaker-sandbox")
            defer { try? FileManager.default.removeItem(at: embeddingCache) }
            let speaker = try await WeSpeakerModel.fromPretrained(engine: .coreml, cacheDir: embeddingCache)
            let vector = speaker.embed(audio: samples, sampleRate: 16000)
            guard vector.count == 256, vector.allSatisfy(\.isFinite), vector.reduce(0, { $0 + $1 * $1 }) > 0.99 else { throw ProbeError.invalid }
            log.notice("SANDBOX_COMMUNITY_PASSED: downloaded and ran Community-1 and WeSpeaker on synthetic audio in signed sandbox")
        } catch { log.error("SANDBOX_COMMUNITY_FAILED: \(String(describing: error), privacy: .public)") }
    }
    enum ProbeError: Error { case invalid }
}
@main struct MyApp: App {
    @NSApplicationDelegateAdaptor(SpeakerSandboxDelegate.self) var delegate
    var body: some Scene { Settings { Text("Speaker sandbox fixture") } }
}
