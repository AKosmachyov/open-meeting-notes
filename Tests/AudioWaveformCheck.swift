import AVFoundation
import Foundation

@main struct AudioWaveformCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("waveform-check-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let relative = "test/tone.caf"
        let fileURL = root.appendingPathComponent("audio").appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let format = AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000)!
        buffer.frameLength = 8_000
        for index in 0..<8_000 { buffer.floatChannelData![0][index] = 0.5 }
        try AVAudioFile(forWriting: fileURL, settings: format.settings).write(from: buffer)
        var meeting = Meeting(id: UUID(), title: "Waveform", createdAt: .now)
        meeting.recordingSession = RecordingSessionMetadata(state: .finished, activeDuration: 4)
        meeting.audio = [AudioSource(id: UUID(), kind: "microphone", chunks: [AudioChunk(id: UUID(), relativePath: relative, originalRange: AudioRange(start: 1, end: 2))])]
        let plan = try PlaybackPlan(meeting: meeting, sourceID: nil)
        let values = await AudioWaveform(repository: LocalMeetingRepository(root: root)).samples(for: plan)
        precondition(values.count == 160)
        precondition(values[39] == 0 && values[80] == 0, "Audio must not bleed into adjacent silent buckets")
        precondition(values[40] > 0.4 && values[79] > 0.4, "Audio must produce peaks across its interval")
        let impulseURL = root.appendingPathComponent("audio/test/impulse.caf")
        for index in 0..<8_000 { buffer.floatChannelData![0][index] = 0 }
        buffer.floatChannelData![0][10] = 0.8
        buffer.floatChannelData![0][7_999] = 0.7
        try AVAudioFile(forWriting: impulseURL, settings: format.settings).write(from: buffer)
        meeting.audio[0].chunks[0].relativePath = "test/impulse.caf"
        let impulsePlan = try PlaybackPlan(meeting: meeting, sourceID: nil)
        let impulses = await AudioWaveform(repository: LocalMeetingRepository(root: root)).samples(for: impulsePlan)
        precondition(impulses[40] > 0.7 && impulses[79] > 0.6, "Short peaks must not disappear between samples")
        precondition(impulses[41] == 0 && impulses[78] == 0, "Silence between peaks must remain silent")
        let micURL = root.appendingPathComponent("audio/test/trim-mic.caf")
        for index in 0..<8_000 { buffer.floatChannelData![0][index] = (2_000..<4_000).contains(index) ? 0.5 : 0 }
        try AVAudioFile(forWriting: micURL, settings: format.settings).write(from: buffer)
        let appURL = root.appendingPathComponent("audio/test/trim-app.caf")
        for index in 0..<8_000 { buffer.floatChannelData![0][index] = (4_000..<6_000).contains(index) ? 0.8 : 0 }
        try AVAudioFile(forWriting: appURL, settings: format.settings).write(from: buffer)
        let microphone = meeting.audio[0].id
        meeting.audio[0].chunks[0].relativePath = "test/trim-mic.caf"
        meeting.audio.append(AudioSource(id: UUID(), kind: "application", chunks: [AudioChunk(id: UUID(), relativePath: "test/trim-app.caf", originalRange: .init(start: 1, end: 2))]))
        meeting.activeRange = .init(start: 1.25, end: 1.75)
        let combined = await AudioWaveform(repository: LocalMeetingRepository(root: root)).samples(for: try PlaybackPlan(meeting: meeting, sourceID: nil))
        let microphoneOnly = await AudioWaveform(repository: LocalMeetingRepository(root: root)).samples(for: try PlaybackPlan(meeting: meeting, sourceID: microphone))
        precondition(combined[10] > 0.4 && combined[70] > 0.4 && combined[90] > 0.7 && combined[150] > 0.7,
                     "Trimmed waveform must use the correct offsets for both sources")
        precondition(microphoneOnly[10] > 0.4 && microphoneOnly[150] == 0,
                     "A source-specific waveform must not include another source")
        print("Audio waveform sampling checks passed")
    }
}
