import Foundation

/// A serial-queue-owned cleanup stack. Failed cleanup retains that action and its
/// dependencies so a later stop can retry without destroying resources underneath it.
final class CaptureResourceStack: @unchecked Sendable {
    nonisolated(unsafe) private var actions: [@Sendable () throws -> Void] = []

    nonisolated func push(_ action: @escaping @Sendable () throws -> Void) {
        actions.append(action)
    }

    nonisolated func clear() throws {
        while let action = actions.last {
            try action()
            actions.removeLast()
        }
    }
}
