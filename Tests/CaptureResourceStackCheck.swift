import Foundation

final class EventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []
    func add(_ value: String) { lock.lock(); defer { lock.unlock() }; events.append(value) }
    func snapshot() -> [String] { lock.lock(); defer { lock.unlock() }; return events }
}

private enum TestFailure: Error { case once }
final class FailOnce: @unchecked Sendable {
    private var failed = false
    func run() throws { if !failed { failed = true; throw TestFailure.once } }
}

@main struct CaptureResourceStackCheck {
    static func main() throws {
        for acquiredCount in 0...4 {
            let stack = CaptureResourceStack()
            let recorder = EventRecorder()
            let resourceNames = ["tap", "device", "callback", "started"]
            for name in resourceNames.prefix(acquiredCount) { stack.push { recorder.add(name) } }
            try stack.clear()
            try stack.clear()
            precondition(recorder.snapshot() == Array(resourceNames.prefix(acquiredCount).reversed()), "Cleanup must be reverse ordered and idempotent")
        }
        let stack = CaptureResourceStack()
        let recorder = EventRecorder()
        let failure = FailOnce()
        stack.push { recorder.add("tap") }
        stack.push { try failure.run(); recorder.add("device") }
        stack.push { recorder.add("callback") }
        do { try stack.clear(); fatalError("Expected cleanup failure") } catch TestFailure.once {}
        precondition(recorder.snapshot() == ["callback"], "Do not release dependencies after a failed cleanup")
        try stack.clear()
        precondition(recorder.snapshot() == ["callback", "device", "tap"], "Retry should resume cleanup")
        print("Capture resource cleanup checks passed")
    }
}
