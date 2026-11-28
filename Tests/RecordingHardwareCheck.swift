import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

@main struct RecordingHardwareCheck {
    static func main() async {
        do { try await run() } catch { print("HARDWARE_CHECK_ERROR: \(error)"); exit(1) }
    }
    static func run() async throws {
        guard CommandLine.arguments.count == 3 else { throw CheckError.argument }
        let selector = CommandLine.arguments[1]
        let root = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
        guard let device = AVCaptureDevice.default(for: .audio) ?? devices.first else { throw CheckError.microphone }
        print("microphone device=\(device.localizedName) authorization=\(AVCaptureDevice.authorizationStatus(for: .audio).rawValue)")
        let processIDs: [UInt32]
        if selector.hasPrefix("bundle:") {
            let group = String(selector.dropFirst("bundle:".count))
            let sources = try await MainActor.run { try MacCaptureSourceDiscovery().applications() }
            guard let source = sources.first(where: { $0.id == group }), !source.processObjectIDs.isEmpty else { throw CheckError.argument }
            processIDs = source.processObjectIDs
        } else {
            guard var pid = Int32(selector) else { throw CheckError.argument }
            var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var processID: AudioObjectID = 0
            var size = UInt32(MemoryLayout<AudioObjectID>.size)
            let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &processID)
            guard status == noErr && processID != 0 else { throw CheckError.process(status) }
            processIDs = [processID]
        }
        let repository = LocalMeetingRepository(root: root)
        let meetingID = UUID(), revisionID = UUID(), micID = UUID(), appID = UUID()
        try await repository.save(Meeting(id: meetingID, title: "Local capture check", createdAt: .now, audioRevisionID: revisionID))
        let clock = MacRecordingClock()
        let timeline = RecordingHostTimeline()
        let mw = RecordingChunkWriter(root: root, meetingID: meetingID, revisionID: revisionID, sourceID: micID, sourceKind: "microphone", maxChunkSeconds: 1, committer: repository)
        let aw = RecordingChunkWriter(root: root, meetingID: meetingID, revisionID: revisionID, sourceID: appID, sourceKind: "application", maxChunkSeconds: 1, committer: repository)
        let mi = RecordingWriterIngress(writer: mw, sourceID: micID, capacity: 64)
        let ai = RecordingWriterIngress(writer: aw, sourceID: appID, capacity: 64, cutoffOnSourceFailure: true)
        let mic = MicrophoneRecordingCapture(sourceID: micID, timeline: timeline, router: RecordingAudioRouter(writer: mi, consumer: nil))
        let app = ProcessAudioRecordingCapture(sourceID: appID, timeline: timeline, router: RecordingAudioRouter(writer: ai, consumer: nil))
        let pipeline = RecordingPipeline(timeline: timeline, clock: clock,
            microphone: RecordingTrack(sourceID: micID, source: MicrophoneTrackSource(capture: mic, deviceID: device.uniqueID), ingress: mi),
            applicationAudio: RecordingTrack(sourceID: appID, source: ApplicationAudioTrackSource(capture: app, processObjectIDs: processIDs), ingress: ai))
        print("start \(try await pipeline.start())")
        try await Task.sleep(for: .seconds(4))
        print("stop \(try await pipeline.stop())")
        print("microphone \(mic.report())")
        print("application \(app.report())")
        let meetings = try await repository.list()
        for source in meetings[0].audio {
            print("SOURCE \(source.kind) chunks=\(source.chunks.count) ranges=\(source.chunks.map { $0.originalRange })")
            for chunk in source.chunks {
                let file = try AVAudioFile(forReading: root.appendingPathComponent("audio").appendingPathComponent(chunk.relativePath))
                let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
                try file.read(into: buf)
                var peak: Float = 0
                if let channels = buf.floatChannelData { for c in 0..<Int(buf.format.channelCount) { for i in 0..<Int(buf.frameLength) { peak = max(peak, abs(channels[c][i])) } } }
                print("CHUNK frames=\(buf.frameLength) peak=\(peak)")
            }
        }
        print("gaps \(meetings[0].audioGaps ?? [])")
    }
    enum CheckError: Error { case argument, microphone, process(OSStatus) }
}
