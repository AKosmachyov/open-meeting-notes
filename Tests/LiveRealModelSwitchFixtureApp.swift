import AppKit
import AVFoundation
import Foundation
import OSLog
import SwiftUI

struct RealSwitchClock: RecordingMonotonicClock {
    let end: UInt64
    nonisolated func nowNanoseconds() -> UInt64 { end }
}
struct RealSwitchSource: RecordingCaptureSource { func start() async throws {} ; func stop() async throws {} }
@MainActor final class RealSwitchDelegate: NSObject, NSApplicationDelegate {
    private let log = Logger(subsystem: "dev.openmeetingnotes.fixture", category: "switch-real")
    func applicationDidFinishLaunching(_ notification: Notification) { Task { await check(); NSApp.terminate(nil) } }
    func check() async {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("OMN-T022-Real-Fixture")
        var cleanup = false, stage = "setup"
        defer { if cleanup { try? FileManager.default.removeItem(at: root) } }
        do {
            let catalog = try BundledModelCatalog(url: Bundle.main.url(forResource: "model-catalog", withExtension: "json")!).load()
            let descriptor = catalog.models.first { $0.id == "nemotron-3.5-asr-q8" }!
            let repository = LocalMeetingRepository(root: root)
            let startup = RecordingStartup(root: root, repository: repository)
            let assets = ModelAssetService(repository: LocalModelAssetRepository(root: root, downloader: URLSessionModelDownloader()), prepareOwnership: { try await startup.prepare() })
            if try await assets.inventory().installed.isEmpty {
                try await assets.install(descriptor) { _, _ in }
                log.notice("Switch fixture model installed; relaunch for inference")
                return
            }
            cleanup = true
            let audioURL = Bundle.main.url(forResource: "omn-t022-synthetic", withExtension: "wav")!
            let audio = try AVAudioFile(forReading: audioURL, commonFormat: .pcmFormatFloat32, interleaved: false)
            guard audio.processingFormat.sampleRate == 16_000, audio.processingFormat.channelCount == 1,
                  let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(audio.length)) else { throw TranscriptionError.invalidInput }
            try audio.read(into: buffer)
            guard let channel = buffer.floatChannelData?[0] else { throw TranscriptionError.invalidInput }
            let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            let duration = Double(samples.count * 3) / 16_000
            let meeting = UUID(), revision = UUID(), first = UUID(), second = UUID()
            try await repository.save(Meeting(id: meeting, title: "Synthetic switch fixture", createdAt: .now,
                audio: [.init(id: first, kind: "microphone", chunks: []), .init(id: second, kind: "application", chunks: [])], audioRevisionID: revision))
            let store = try LiveTranscriptSidecarStore(root: root, meetingID: meeting, revisionID: revision, sourceIDs: [first, second])
            let initial = AppleSpeechLiveTranscriber()
            let registry = LiveSessionRegistry(initial: initial, resolve: { id in
                if id == nil { return await MainActor.run { AppleSpeechLiveTranscriber() } }
                guard id == descriptor.id else { throw TranscriptionError.unsupportedMode }
                return await MainActor.run { LocalModelLiveTranscriber(descriptor: descriptor, assets: assets) }
            }, loadOptions: { [] })
            let firstInput = AudioConsumerHandoff(capacity: 64), secondInput = AudioConsumerHandoff(capacity: 64)
            let request = LiveTranscriptionRequest(inputRevisionID: revision, options: .init(languageHints: ["en-US"], requireLanguageRestriction: false))
            let firstBoard = LiveSourceSwitchboard(input: firstInput, store: store, meetingID: meeting, sourceID: first, request: request, startTime: 0, nextGeneration: { await registry.nextGeneration() })
            let secondBoard = LiveSourceSwitchboard(input: secondInput, store: store, meetingID: meeting, sourceID: second, request: request, startTime: 0, nextGeneration: { await registry.nextGeneration() })
            await registry.add([first: firstBoard, second: secondBoard])
            let firstWriter = RecordingChunkWriter(root: root, meetingID: meeting, revisionID: revision, sourceID: first, sourceKind: "microphone", committer: repository)
            let secondWriter = RecordingChunkWriter(root: root, meetingID: meeting, revisionID: revision, sourceID: second, sourceKind: "application", committer: repository)
            let firstIngress = RecordingWriterIngress(writer: firstWriter, sourceID: first, capacity: 128)
            let secondIngress = RecordingWriterIngress(writer: secondWriter, sourceID: second, capacity: 128)
            let firstRouter = RecordingAudioRouter(writer: firstIngress, consumer: firstInput), secondRouter = RecordingAudioRouter(writer: secondIngress, consumer: secondInput)
            let timeline = RecordingHostTimeline(originNanoseconds: 1), clock = RealSwitchClock(end: UInt64((duration * 1_000_000_000).rounded(.up)) + 1)
            let pipeline = RecordingPipeline(timeline: timeline, clock: clock,
                microphone: RecordingTrack(sourceID: first, source: RealSwitchSource(), ingress: firstIngress, consumer: firstInput),
                applicationAudio: RecordingTrack(sourceID: second, source: RealSwitchSource(), ingress: secondIngress, consumer: secondInput))
            let segment = SwitchableLiveRecordingSessionSegment(recording: PipelineRecordingSessionSegment(pipeline: pipeline, timeline: timeline, clock: clock), boards: [first: firstBoard, second: secondBoard], initial: initial)
            _ = try await segment.begin()
            func feed(_ pass: Int) throws {
                var offset = 0
                while offset < samples.count {
                    let end = min(offset + 4_000, samples.count)
                    let data = Array(samples[offset..<end]).withUnsafeBytes { Data($0) }
                    let start = Double(pass * samples.count + offset) / 16_000
                    guard firstRouter.offer(.init(sourceID: first, start: start, sampleRate: 16_000, channels: 1, samples: data)).writer == .accepted,
                          secondRouter.offer(.init(sourceID: second, start: start, sampleRate: 16_000, channels: 1, samples: data)).writer == .accepted else { throw TranscriptionError.interrupted }
                    offset = end
                }
            }
            func waitForText() async throws {
                for _ in 0..<1000 {
                    let first = await firstBoard.snapshot(), second = await secondBoard.snapshot()
                    if (first.hypothesis != nil || first.latestFinal != nil) && (second.hypothesis != nil || second.latestFinal != nil) { return }
                    if [.unavailable, .failed].contains(first.state) || [.unavailable, .failed].contains(second.state) { throw TranscriptionError.unavailable }
                    try await Task.sleep(for: .milliseconds(20))
                }
                throw TranscriptionError.invalidOutput
            }
            stage = "Apple live"
            try feed(0); try await waitForText()
            stage = "Nemotron live"
            try await registry.switchModel(to: descriptor.id)
            try feed(1); try await waitForText()
            stage = "Apple live again"
            try await registry.switchModel(to: nil)
            try feed(2); try await waitForText()
            stage = "saving"
            _ = try await segment.finish()
            for _ in 0..<500 {
                let live = await store.snapshot()
                if Set(live.segments.compactMap(\.sourceID)).isSuperset(of: [first, second]) { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            let saved = try await repository.list().first!
            for id in [first, second] {
                guard let source = saved.audio.first(where: { $0.id == id }) else { throw TranscriptionError.invalidOutput }
                var frames: AVAudioFramePosition = 0
                for chunk in source.chunks {
                    frames += try AVAudioFile(forReading: root.appendingPathComponent("audio").appendingPathComponent(chunk.relativePath)).length
                }
                guard frames == samples.count * 3 else { throw TranscriptionError.invalidOutput }
            }
            let record = await store.snapshot()
            guard record.gaps.contains(where: { $0.sourceID == first }), record.gaps.contains(where: { $0.sourceID == second }) else { throw TranscriptionError.invalidOutput }
            log.notice("Apple-Nemotron-Apple switches produced live text and preserved both complete synthetic audio tracks")
        } catch { cleanup = true; log.error("Real switch fixture failed at \(stage, privacy: .public): \(String(describing: error), privacy: .public)") }
    }
}
@main struct MyApp: App {
    @NSApplicationDelegateAdaptor(RealSwitchDelegate.self) var delegate
    var body: some Scene { Settings { Text("Real model switch fixture") } }
}
