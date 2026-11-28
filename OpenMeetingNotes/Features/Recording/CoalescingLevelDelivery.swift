import Foundation

/// A meter may drop intermediate values. At most one delivery task is queued;
/// the producer never waits for the main actor or for the lock.
final class CoalescingLevelDelivery: @unchecked Sendable {
    private let lock = NSLock()
    nonisolated(unsafe) private var pending: Float?
    nonisolated(unsafe) private var scheduled = false
    private let receive: @MainActor @Sendable (Float) -> Void

    nonisolated init(receive: @escaping @MainActor @Sendable (Float) -> Void) {
        self.receive = receive
    }

    nonisolated func submit(_ value: Float) {
        guard lock.try() else { return }
        pending = value
        guard !scheduled else { lock.unlock(); return }
        scheduled = true
        lock.unlock()
        Task { @MainActor [weak self] in self?.deliver() }
    }

    @MainActor private func deliver() {
        lock.lock()
        let value = pending
        pending = nil
        scheduled = false
        lock.unlock()
        if let value { receive(value) }
    }
}
