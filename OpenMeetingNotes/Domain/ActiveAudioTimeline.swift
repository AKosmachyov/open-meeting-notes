import Foundation

/// Converts between the immutable recording timeline and the currently active
/// range. The active coordinates always start at zero, including silent gaps.
nonisolated struct ActiveAudioTimeline: Equatable, Sendable {
    enum TimelineError: Error { case invalidRange }
    let originalRange: AudioRange

    init(originalDuration: Double, activeRange: AudioRange?) throws {
        guard originalDuration.isFinite, originalDuration >= 0 else { throw TimelineError.invalidRange }
        let range = activeRange ?? AudioRange(start: 0, end: originalDuration)
        guard range.start.isFinite, range.end.isFinite, range.start >= 0,
              range.end >= range.start, range.end <= originalDuration else { throw TimelineError.invalidRange }
        originalRange = range
    }

    var duration: Double { originalRange.end - originalRange.start }
    func originalTime(forActive time: Double) -> Double? {
        guard time.isFinite, (0...duration).contains(time) else { return nil }
        return originalRange.start + time
    }
    func activeTime(forOriginal time: Double) -> Double? {
        guard time.isFinite, (originalRange.start...originalRange.end).contains(time) else { return nil }
        return time - originalRange.start
    }
    func intersection(_ range: AudioRange) -> AudioRange? {
        guard range.start.isFinite, range.end.isFinite, range.start >= 0, range.end >= range.start else { return nil }
        let start = max(originalRange.start, range.start), end = min(originalRange.end, range.end)
        return end > start ? AudioRange(start: start, end: end) : nil
    }
}
