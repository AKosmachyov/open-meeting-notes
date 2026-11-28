import AppKit
import AVFoundation
import Foundation
import Darwin
import OSLog
import SwiftUI

struct ReliabilityFixtureClock: RecordingMonotonicClock {
    let end: UInt64
    nonisolated func nowNanoseconds() -> UInt64 { end }
}
struct ReliabilityFixtureSource: RecordingCaptureSource { func start() async throws {} ; func stop() async throws {} }
@MainActor final class ReliabilityFixtureDelegate: NSObject, NSApplicationDelegate {
    private let log = Logger(subsystem: "dev.openmeetingnotes.fixture", category: "t026-reliability")
    func applicationDidFinishLaunching(_ notification: Notification) { Task { await check(); NSApp.terminate(nil) } }
    func check() async {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("OMN-T026-Reliability-Fixture")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let audioURL = Bundle.main.url(forResource: "omn-t026-synthetic", withExtension: "wav")!
            let audio = try AVAudioFile(forReading: audioURL, commonFormat: .pcmFormatFloat32, interleaved: false)
            guard audio.processingFormat.sampleRate == 16_000, audio.processingFormat.channelCount == 1,
                  let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(audio.length)) else { throw TranscriptionError.invalidInput }
            try audio.read(into: buffer)
            guard let channel = buffer.floatChannelData?[0] else { throw TranscriptionError.invalidInput }
            let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            let duration = Double(samples.count) / 16_000
            let meeting = UUID(), revision = UUID(), first = UUID(), second = UUID()
            let repository = LocalMeetingRepository(root: root)
            try await repository.save(Meeting(id: meeting, title: "Synthetic fixture", createdAt: .now,
                audio: [.init(id: first, kind: "microphone", chunks: []), .init(id: second, kind: "application", chunks: [])], audioRevisionID: revision))
            let store = try LiveTranscriptSidecarStore(root: root, meetingID: meeting, revisionID: revision, sourceIDs: [first, second])
            let firstHandoff = AudioConsumerHandoff(capacity: 32), secondHandoff = AudioConsumerHandoff(capacity: 32)
            let request = LiveTranscriptionRequest(inputRevisionID: revision, options: .init(languageHints: ["en-US"], requireLanguageRestriction: false))
            let firstLive = LiveTranscriptionCoordinator(handoff: firstHandoff, transcriber: AppleSpeechLiveTranscriber(), request: request, store: store, meetingID: meeting, sourceID: first, startTime: 0)
            let secondLive = LiveTranscriptionCoordinator(handoff: secondHandoff, transcriber: AppleSpeechLiveTranscriber(), request: request, store: store, meetingID: meeting, sourceID: second, startTime: 0)
            let firstWriter = RecordingChunkWriter(root: root, meetingID: meeting, revisionID: revision, sourceID: first, sourceKind: "microphone", committer: repository)
            let secondWriter = RecordingChunkWriter(root: root, meetingID: meeting, revisionID: revision, sourceID: second, sourceKind: "application", committer: repository)
            let firstIngress = RecordingWriterIngress(writer: firstWriter, sourceID: first, capacity: 32)
            let secondIngress = RecordingWriterIngress(writer: secondWriter, sourceID: second, capacity: 32)
            let firstRouter = RecordingAudioRouter(writer: firstIngress, consumer: firstHandoff)
            let secondRouter = RecordingAudioRouter(writer: secondIngress, consumer: secondHandoff)
            let timeline = RecordingHostTimeline(originNanoseconds: 1)
            let clock = ReliabilityFixtureClock(end: UInt64((duration * 1_000_000_000).rounded(.up)) + 1)
            let pipeline = RecordingPipeline(timeline: timeline, clock: clock,
                microphone: RecordingTrack(sourceID: first, source: ReliabilityFixtureSource(), ingress: firstIngress, consumer: firstHandoff),
                applicationAudio: RecordingTrack(sourceID: second, source: ReliabilityFixtureSource(), ingress: secondIngress, consumer: secondHandoff))
            let wrapper = LiveRecordingSessionSegment(recording: PipelineRecordingSessionSegment(pipeline: pipeline, timeline: timeline, clock: clock), consumers: [first: firstLive, second: secondLive])
            var before = rusage(); _ = getrusage(RUSAGE_SELF, &before)
            let started = ProcessInfo.processInfo.systemUptime
            _ = try await wrapper.begin()
            var offset = 0, sawDuringRecording = false
            var firstTextSeconds = 0.0
            while offset < samples.count {
                let end = min(offset + 4_000, samples.count)
                let data = Array(samples[offset..<end]).withUnsafeBytes { Data($0) }
                let start = Double(offset) / 16_000
                let firstResult = firstRouter.offer(.init(sourceID: first, start: start, sampleRate: 16_000, channels: 1, samples: data))
                let secondResult = secondRouter.offer(.init(sourceID: second, start: start, sampleRate: 16_000, channels: 1, samples: data))
                guard firstResult.writer == .accepted, secondResult.writer == .accepted else { throw TranscriptionError.interrupted }
                offset = end
                if offset >= 48_000 && !sawDuringRecording {
                    for _ in 0..<200 {
                        let snapshot = await firstLive.snapshot()
                        if snapshot.hypothesis != nil || snapshot.latestFinal != nil { sawDuringRecording = true; firstTextSeconds = ProcessInfo.processInfo.systemUptime - started; break }
                        if snapshot.state == .failed || snapshot.state == .unavailable { throw TranscriptionError.unavailable }
                        try await Task.sleep(for: .milliseconds(20))
                    }
                }
            }
            guard sawDuringRecording else { throw TranscriptionError.invalidOutput }
            _ = try await wrapper.finish()
            for _ in 0..<500 {
                let data = await store.snapshot()
                if Set(data.segments.compactMap(\.sourceID)).isSuperset(of: [first, second]) { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            let live = await store.snapshot()
            let saved = try await repository.list().first!
            guard Set(live.segments.compactMap(\.sourceID)).isSuperset(of: [first, second]) else { throw TranscriptionError.invalidOutput }
            for id in [first, second] {
                guard let chunk = saved.audio.first(where: { $0.id == id })?.chunks.first else { throw TranscriptionError.invalidInput }
                let file = try AVAudioFile(forReading: root.appendingPathComponent("audio").appendingPathComponent(chunk.relativePath))
                guard file.length == samples.count else { throw TranscriptionError.invalidOutput }
            }
            let reopened = try LiveTranscriptSidecarStore(root: root, meetingID: meeting, revisionID: revision, sourceIDs: [first, second], create: false)
            guard await reopened.snapshot().segments.count == live.segments.count else { throw TranscriptionError.invalidOutput }
            var after = rusage(); _ = getrusage(RUSAGE_SELF, &after)
            func seconds(_ value: timeval) -> Double { Double(value.tv_sec) + Double(value.tv_usec) / 1_000_000 }
            let cpu = seconds(after.ru_utime) + seconds(after.ru_stime) - seconds(before.ru_utime) - seconds(before.ru_stime)
            let wall = ProcessInfo.processInfo.systemUptime - started
            log.notice("T026 Apple synthetic two-source: audio_seconds=\(duration, privacy: .public), first_text_wall_seconds=\(firstTextSeconds, privacy: .public), total_wall_seconds=\(wall, privacy: .public), cpu_seconds=\(cpu, privacy: .public), peak_process_rss_bytes=\(after.ru_maxrss, privacy: .public), frames_per_source=\(samples.count, privacy: .public), gaps=\(live.gaps.count, privacy: .public)")
        } catch { log.error("T026 reliability fixture failed: \(String(describing: error), privacy: .public)") }
    }
}
@main struct MyApp: App {
    @NSApplicationDelegateAdaptor(ReliabilityFixtureDelegate.self) var delegate
    var body: some Scene { Settings { Text("Transcription reliability fixture") } }
}
