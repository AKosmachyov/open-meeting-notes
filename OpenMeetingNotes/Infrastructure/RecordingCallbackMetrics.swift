import Foundation
import Synchronization

struct RecordingCallbackReport: Equatable, Sendable {
    let callbacks: Int
    let maxNanoseconds: UInt64
    let deadlineOverruns: Int
}

/// Bounded, content-free measurements. The budget is the audio duration of a
/// callback; it is not a guarantee that the OS scheduled the callback on time.
final class RecordingCallbackMetrics: Sendable {
    private let callbacks = Atomic<Int>(0)
    private let maximum = Atomic<UInt64>(0)
    private let overruns = Atomic<Int>(0)
    nonisolated init() {}

    nonisolated func record(start: UInt64, end: UInt64, budget: UInt64?) {
        _ = callbacks.wrappingAdd(1, ordering: .relaxed)
        guard end >= start else { return }
        let duration = end - start
        var current = maximum.load(ordering: .relaxed)
        while duration > current {
            let result = maximum.compareExchange(expected: current, desired: duration, ordering: .relaxed)
            if result.exchanged { break }
            current = result.original
        }
        if let budget, budget > 0, duration > budget { _ = overruns.wrappingAdd(1, ordering: .relaxed) }
    }

    nonisolated func report() -> RecordingCallbackReport {
        RecordingCallbackReport(callbacks: callbacks.load(ordering: .relaxed),
                                maxNanoseconds: maximum.load(ordering: .relaxed),
                                deadlineOverruns: overruns.load(ordering: .relaxed))
    }
}
