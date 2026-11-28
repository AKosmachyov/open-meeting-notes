import AVFoundation
import Foundation

@main struct MacAudioPlaybackCheck {
    @MainActor static func main() async throws {
        try checkOutputProcessing()
        guard CommandLine.arguments.count == 2 else { fatalError("Provide a local CAF fixture") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-playback-check-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceID = UUID(), meetingID = UUID()
        let directory = root.appendingPathComponent("audio/\(meetingID.uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let copy = directory.appendingPathComponent("fixture.caf")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[1]), to: copy)
        let file = try AVAudioFile(forReading: copy)
        let available = Double(file.length) / file.processingFormat.sampleRate
        guard available >= 2 else { fatalError("Fixture must contain at least two seconds") }
        let chunk = AudioChunk(id: UUID(), relativePath: "\(meetingID.uuidString)/fixture.caf", originalRange: AudioRange(start: 0, end: 2))
        let missing = AudioChunk(id: UUID(), relativePath: "\(meetingID.uuidString)/missing.caf", originalRange: AudioRange(start: 3, end: 4))
        try Data("not an audio file".utf8).write(to: directory.appendingPathComponent("corrupt.caf"))
        let corrupt = AudioChunk(id: UUID(), relativePath: "\(meetingID.uuidString)/corrupt.caf", originalRange: AudioRange(start: 4, end: 5))
        let secondSource = AudioSource(id: UUID(), kind: "application", chunks: [AudioChunk(id: UUID(), relativePath: chunk.relativePath, originalRange: chunk.originalRange)])
        let meeting = Meeting(id: meetingID, title: "Fixture", createdAt: .now, audio: [AudioSource(id: sourceID, kind: "microphone", chunks: [chunk, missing, corrupt]), secondSource])
        let playback = MacAudioPlayback(repository: LocalMeetingRepository(root: root))
        try await playback.prepare(plan: PlaybackPlan(meeting: meeting, sourceID: nil))
        precondition(playback.duration == 5 && playback.unavailableChunkCount == 2)
        try playback.preview(range: AudioRange(start: 0, end: 4))
        try await Task.sleep(for: .milliseconds(4400))
        precondition(!playback.isPlaying && playback.position == 4, "Voice sample must stop after four seconds")
        try playback.setRate(2)
        try playback.preview(range: AudioRange(start: 0.5, end: 1))
        try await Task.sleep(for: .milliseconds(850))
        precondition(!playback.isPlaying && playback.position == 1 && playback.rate == 2,
                     "Preview must stop at its boundary and preserve normal speed")
        try playback.preview(range: AudioRange(start: 0, end: 0.5))
        try await Task.sleep(for: .milliseconds(150))
        try playback.preview(range: AudioRange(start: 1, end: 1.5))
        try await Task.sleep(for: .milliseconds(400))
        precondition(playback.isPlaying && playback.position >= 1,
                     "An old preview completion must not stop its replacement")
        try await Task.sleep(for: .milliseconds(450))
        precondition(!playback.isPlaying && playback.position == 1.5)
        try playback.preview(range: AudioRange(start: 2.2, end: 2.7))
        try await Task.sleep(for: .milliseconds(850))
        precondition(!playback.isPlaying && playback.position == 2.7, "A silent preview must finish")
        try playback.preview(range: AudioRange(start: 1, end: 1.01))
        try await Task.sleep(for: .milliseconds(400))
        precondition(!playback.isPlaying && playback.position == 1.01, "Very short selections must finish")
        try playback.preview(range: AudioRange(start: 0, end: 0.5))
        playback.pause()
        try playback.seek(to: 1)
        try playback.setRate(1)
        try playback.play()
        try await Task.sleep(for: .milliseconds(850))
        precondition(playback.isPlaying && playback.position > 1.4,
                     "Cancelled previews must not stop normal play: playing=\(playback.isPlaying), position=\(playback.position)")
        playback.pause()
        try playback.seek(to: 0)
        try playback.play()
        try await Task.sleep(for: .milliseconds(800))
        playback.pause()
        let paused = playback.position
        precondition(paused > 0.3 && paused < 2, "Playback position did not advance")
        try playback.seek(to: 1)
        precondition(abs(playback.position - 1) < 0.01)
        try playback.play()
        try await Task.sleep(for: .milliseconds(400))
        playback.pause()
        precondition(playback.position > 1.1)
        try playback.seek(to: 2.2)
        try playback.play()
        try await Task.sleep(for: .milliseconds(400))
        playback.pause()
        precondition(playback.position > 2.3, "Silent gaps must advance the timeline")
        try playback.seek(to: 0)
        try playback.setRate(2)
        try playback.play()
        try await Task.sleep(for: .milliseconds(800))
        playback.pause()
        let fastPosition = playback.position
        precondition(fastPosition > 0.8 && fastPosition < 2.2, "2x playback must advance the source timeline")
        try playback.setVolumeBoost(2)
        let beforeGain = playback.position
        precondition(playback.volumeBoost == 2 && playback.position == beforeGain && !playback.isPlaying)
        try playback.setRate(0.75)
        let beforeSlow = playback.position
        try playback.play()
        try await Task.sleep(for: .milliseconds(300))
        let beforeLiveGain = playback.position
        try playback.setVolumeBoost(0.5)
        precondition(playback.isPlaying && abs(playback.position - beforeLiveGain) < 0.05)
        let beforeLiveRate = playback.position
        try playback.setRate(1.25)
        precondition(playback.isPlaying && abs(playback.position - beforeLiveRate) < 0.05,
                     "Changing speed must preserve the current source position")
        try playback.setRate(0.75)
        try await Task.sleep(for: .milliseconds(900))
        playback.pause()
        let slowAdvance = playback.position - beforeSlow
        precondition(slowAdvance > 0.45 && slowAdvance < 1.2, "0.75x playback must advance the source timeline")
        print("Speed measurements: 2x position=\(fastPosition), 0.75x advance=\(slowAdvance)")
        playback.stop()
        precondition(!playback.isPlaying && playback.position == 0)
        let manyChunks = (0..<129).map { index in
            AudioChunk(id: UUID(), relativePath: chunk.relativePath,
                       originalRange: AudioRange(start: Double(index), end: Double(index + 1)))
        }
        let longMeeting = Meeting(id: meetingID, title: "Many chunks", createdAt: .now,
                                  audio: [AudioSource(id: sourceID, kind: "microphone", chunks: manyChunks)])
        try await playback.prepare(plan: PlaybackPlan(meeting: longMeeting, sourceID: nil))
        precondition(playback.duration == 129)
        try playback.preview(range: AudioRange(start: 123.8, end: 124.3))
        try await Task.sleep(for: .milliseconds(850))
        precondition(!playback.isPlaying && playback.position == 124.3, "Preview must span chunk boundaries")
        try playback.seek(to: 123.7)
        try playback.play()
        try await Task.sleep(for: .milliseconds(1800))
        playback.pause()
        precondition(playback.position > 124.7, "Playback must cross later chunk boundaries")
        try await playback.prepare(plan: PlaybackPlan(meeting: meeting, sourceID: nil))
        playback.stop()
        print("Real CAF playback adapter checks passed")
    }

    @MainActor private static func checkOutputProcessing() throws {
        func peak(amplitude: Float, boost: Double) throws -> Float {
            let engine = AVAudioEngine()
            let processing = PlaybackOutputProcessing()
            processing.attach(to: engine)
            let player = AVAudioPlayerNode()
            engine.attach(player)
            let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
            try engine.connectNode(player, to: engine.mainMixerNode, format: format)
            try processing.connect(to: engine)
            processing.setVolumeBoost(boost)
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1024)
            let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000)!
            input.frameLength = input.frameCapacity
            for frame in 0..<Int(input.frameLength) {
                input.floatChannelData![0][frame] = amplitude * Float(sin(Double(frame) * 2 * .pi * 440 / 48_000))
            }
            player.scheduleBuffer(input)
            try engine.start()
            try player.playAudio(at: nil)
            defer { engine.stop() }
            let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024)!
            var result: Float = 0
            for _ in 0..<46 {
                let status = try engine.renderOffline(1024, to: output)
                precondition(status == .success)
                for frame in 0..<Int(output.frameLength) {
                    let value = output.floatChannelData![0][frame]
                    precondition(value.isFinite)
                    result = max(result, abs(value))
                }
            }
            return result
        }
        let normal = try peak(amplitude: 0.1, boost: 1)
        let boosted = try peak(amplitude: 0.1, boost: 2)
        let limited = try peak(amplitude: 0.9, boost: 2)
        let muted = try peak(amplitude: 0.9, boost: 0)
        precondition(normal > 0.06 && boosted > normal * 1.9 && boosted < normal * 2.1, "Gain results: normal=\(normal), boosted=\(boosted), limited=\(limited), muted=\(muted)")
        precondition(limited <= 1 && limited > 0.5, "Boosted peaks must be limited before output: \(limited)")
        precondition(muted == 0, "Zero percent must mute playback")
        print("Offline gain/limiter checks passed: normal=\(normal), boosted=\(boosted), limited=\(limited)")
    }

}
