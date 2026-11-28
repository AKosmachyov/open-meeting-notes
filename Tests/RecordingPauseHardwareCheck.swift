import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

/// Short local smoke test. The caller supplies a non-sensitive audio fixture PID
/// and a temporary root, then deletes the root after inspecting the result.
@main struct RecordingPauseHardwareCheck {
    static func main() async throws {
        guard CommandLine.arguments.count == 3, var pid = Int32(CommandLine.arguments[1]),
              let microphone = AVCaptureDevice.default(for: .audio) else { fatalError("Fixture PID, temporary root and microphone required") }
        let root = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id: AudioObjectID = 0, size = UInt32(MemoryLayout<AudioObjectID>.size)
        let result = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &id)
        guard result == noErr, id != 0 else { fatalError("No fixture process object: \(result)") }
        let repository = LocalMeetingRepository(root: root)
        let meeting = UUID(), revision = UUID(), mic = UUID(), app = UUID()
        try await repository.save(Meeting(id: meeting, title: "Pause test", createdAt: .now, audioRevisionID: revision))
        let fixtureID = id
        let factory = MacRecordingSegmentFactory(root: root, repository: repository, meetingID: meeting,
            revisionID: revision, microphoneID: mic, applicationID: app, microphoneDeviceID: microphone.uniqueID,
            resolveApplication: { [fixtureID] }, clock: MacRecordingClock())
        let session = RecordingSessionCoordinator(factory: factory,
            journal: MeetingRecordingSessionJournal(repository: repository, meetingID: meeting, revisionID: revision))
        try await session.start()
        let first = await session.snapshot()
        guard first.state == .recording, first.outcomes.values.allSatisfy({ $0 == .running }) else { fatalError("Source start failed") }
        try await Task.sleep(for: .milliseconds(1200))
        let live = await session.snapshot()
        guard let micStatus = live.tracks[mic], let appStatus = live.tracks[app],
              micStatus.diagnostics.receivedAudio, appStatus.diagnostics.receivedAudio else {
            fatalError("Live source activity was not reported")
        }
        print("liveMicrophoneLevel=\(micStatus.diagnostics.level) liveApplicationLevel=\(appStatus.diagnostics.level)")
        try await session.pause()
        let paused = await session.snapshot()
        guard paused.state == .paused else { fatalError("Pause did not finish") }
        try await Task.sleep(for: .milliseconds(1200))
        let stillPaused = await session.snapshot()
        guard paused.elapsed == stillPaused.elapsed else { fatalError("Elapsed time advanced during pause") }
        try await session.resume()
        let resumed = await session.snapshot()
        guard resumed.state == .recording, resumed.outcomes.values.allSatisfy({ $0 == .running }) else { fatalError("Resume failed") }
        try await Task.sleep(for: .milliseconds(1200))
        try await session.stop()
        let stopped = await session.snapshot()
        guard stopped.state == .finished else { fatalError("Stop failed: \(stopped.state)") }
        let saved = try await LocalMeetingRepository(root: root).list()[0]
        guard saved.recordingSession?.state == .finished,
              saved.recordingSession?.activeDuration == stopped.elapsed else { fatalError("Session finalization missing") }
        for source in saved.audio {
            guard source.chunks.count >= 2 else { fatalError("Missing resumed chunks") }
            let times = source.chunks.map(\.originalRange)
            var nonzero = false
            for chunk in source.chunks {
                let file = try AVAudioFile(forReading: root.appendingPathComponent("audio").appendingPathComponent(chunk.relativePath))
                let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
                try file.read(into: pcm)
                if let channels = pcm.floatChannelData {
                    nonzero = nonzero || (0..<Int(pcm.frameLength)).contains { abs(channels[0][$0]) > 0.00001 }
                }
            }
            print("source=\(source.kind) chunks=\(source.chunks.count) nonzero=\(nonzero) ranges=\(times)")
        }
        print("pausedElapsed=\(paused.elapsed) finalElapsed=\(stopped.elapsed) metadata=finished")
        print("gaps=\(saved.audioGaps?.count ?? 0)")
    }
}
