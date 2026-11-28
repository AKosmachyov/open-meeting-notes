import Foundation
import Synchronization

/// A one-way gate: once source scope is uncertain, this capture instance must
/// not intentionally enqueue more process audio. In-flight callbacks can race
/// the transition; a fresh capture requires a fresh user selection.
final class ProcessSelectionGate: Sendable {
    private let closed = Atomic<Bool>(false)
    private let suppressed = Atomic<Int>(0)
    nonisolated init() {}
    nonisolated func close() { closed.store(true, ordering: .releasing) }
    nonisolated func isOpen() -> Bool { !closed.load(ordering: .acquiring) }
    nonisolated func recordSuppressed() { _ = suppressed.wrappingAdd(1, ordering: .relaxed) }
    nonisolated func suppressedCount() -> Int { suppressed.load(ordering: .relaxed) }
}
