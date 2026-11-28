@preconcurrency import AVFoundation
import Foundation

@main struct MicrophoneSessionEventsCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mic-event-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = LocalMeetingRepository(root: root)
        let meetingID = UUID(), revisionID = UUID(), sourceID = UUID()
        try await repository.save(Meeting(id: meetingID, title: "Event test", createdAt: .now, audioRevisionID: revisionID))
        let writer = RecordingChunkWriter(root: root, meetingID: meetingID, revisionID: revisionID,
                                          sourceID: sourceID, sourceKind: "microphone", maxChunkSeconds: 0.5, committer: repository)
        let timeline = RecordingHostTimeline(originNanoseconds: 100)
        let ingress = RecordingWriterIngress(writer: writer, sourceID: sourceID, capacity: 1)
        let tracker = MicrophoneInterruptionTracker(timeline: timeline, marker: writer.failureMarker,
            now: { 500_000_100 }, persist: { ingress.markSourceFailure(at: $0) })
        let center = NotificationCenter()
        let session = AVCaptureSession(), other = AVCaptureSession()
        let events = MicrophoneSessionEvents(session: session, center: center,
            onInterruption: { tracker.interrupted() }, onRuntimeError: { tracker.runtimeError() })
        center.post(name: AVCaptureSession.wasInterruptedNotification, object: other)
        center.post(name: AVCaptureSession.wasInterruptedNotification, object: session)
        center.post(name: AVCaptureSession.runtimeErrorNotification, object: session)
        let report = tracker.report()
        precondition(report.interruptions == 1 && report.errors == 1 && report.failureStart == 0.5)
        var pointPersisted = false
        for _ in 0..<200 {
            let live = try await repository.list()[0]
            if live.audioGaps?.contains(where: { $0.reason == .sourceFailure && $0.range.start == 0.5 && $0.range.end == 0.5 }) == true {
                pointPersisted = true; break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        precondition(pointPersisted, "Notification point must be saved without subsequent audio")
        let block = RecordingAudioBlock(sourceID: sourceID, start: 0, sampleRate: 8000, channels: 1,
                                        samples: Data(repeating: 0, count: 8000 * 4))
        try await writer.append(block)
        let live = try await repository.list()[0]
        precondition(live.audioGaps?.contains { $0.sourceID == sourceID && $0.reason == .sourceFailure && $0.range.start == 0.5 && $0.range.end == 1 } == true,
                     "Microphone interruption must be durable before normal stop")
        events.invalidate()
        center.post(name: AVCaptureSession.runtimeErrorNotification, object: session)
        precondition(tracker.report().errors == 1)
        try await writer.finish(at: 1)

        let blockingCenter = NotificationCenter(), blockingSession = AVCaptureSession()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), invalidated = DispatchSemaphore(value: 0)
        let blockingEvents = MicrophoneSessionEvents(session: blockingSession, center: blockingCenter,
            onInterruption: { entered.signal(); release.wait() }, onRuntimeError: {})
        DispatchQueue.global().async {
            blockingCenter.post(name: AVCaptureSession.wasInterruptedNotification, object: blockingSession)
        }
        precondition(entered.wait(timeout: .now() + 2) == .success)
        DispatchQueue.global().async { blockingEvents.invalidate(); invalidated.signal() }
        precondition(invalidated.wait(timeout: .now() + 0.05) == .timedOut, "Invalidation must wait for an in-flight notification")
        release.signal()
        precondition(invalidated.wait(timeout: .now() + 2) == .success)
        print("Microphone session event checks passed")
    }
}
