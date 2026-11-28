import AVFoundation
import Foundation
import Synchronization

/// NotificationCenter may already be executing an observer when it is removed.
/// Registration and shutdown happen off the realtime audio callback.
nonisolated private final class MicrophoneEventDrain: @unchecked Sendable {
    private let lock = NSLock()
    private let group = DispatchGroup()
    private var accepting = true

    nonisolated func run(_ action: @Sendable () -> Void) {
        lock.lock()
        guard accepting else { lock.unlock(); return }
        group.enter()
        lock.unlock()
        defer { group.leave() }
        action()
    }
    nonisolated func close() { lock.lock(); accepting = false; lock.unlock() }
    nonisolated func wait() { group.wait() }
}

/// Owned and invalidated by the capture control queue. Notifications carry no
/// error payload into diagnostics; they only signal that capture was affected.
final class MicrophoneSessionEvents: @unchecked Sendable {
    private let center: NotificationCenter
    private let drain: MicrophoneEventDrain
    nonisolated(unsafe) private var tokens: [NSObjectProtocol] = []

    nonisolated init(session: AVCaptureSession, center: NotificationCenter = .default,
                     onInterruption: @escaping @Sendable () -> Void,
                     onRuntimeError: @escaping @Sendable () -> Void) {
        self.center = center
        let drain = MicrophoneEventDrain()
        self.drain = drain
        tokens = [
            center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { _ in drain.run(onInterruption) },
            center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { _ in drain.run(onRuntimeError) }
        ]
    }

    deinit {
        drain.close()
        for token in tokens { center.removeObserver(token) }
        drain.wait()
    }

    nonisolated func invalidate() {
        drain.close()
        for token in tokens { center.removeObserver(token) }
        tokens.removeAll()
        drain.wait()
    }
}

/// A notification identifies the start of potentially incomplete microphone
/// coverage. It cannot determine the end or whether capture later recovered.
final class MicrophoneInterruptionTracker: Sendable {
    private let interruptions = Atomic<Int>(0)
    private let errors = Atomic<Int>(0)
    private let timeline: RecordingHostTimeline
    private let marker: RecordingSourceFailureMarker
    private let now: @Sendable () -> UInt64
    private let persist: @Sendable (Double) -> Void

    nonisolated init(timeline: RecordingHostTimeline, marker: RecordingSourceFailureMarker,
                     now: @escaping @Sendable () -> UInt64, persist: @escaping @Sendable (Double) -> Void) {
        self.timeline = timeline
        self.marker = marker
        self.now = now
        self.persist = persist
    }

    nonisolated func interrupted() {
        _ = interruptions.wrappingAdd(1, ordering: .relaxed)
        markFailure()
    }

    nonisolated func runtimeError() {
        _ = errors.wrappingAdd(1, ordering: .relaxed)
        markFailure()
    }

    nonisolated func report() -> (interruptions: Int, errors: Int, failureStart: Double?) {
        (interruptions.load(ordering: .relaxed), errors.load(ordering: .relaxed), marker.firstFailure())
    }

    private nonisolated func markFailure() {
        if let start = timeline.seconds(atHostNanoseconds: now()) {
            marker.mark(at: start)
            persist(start)
        }
    }
}
