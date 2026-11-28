import Foundation

@main struct ActiveAudioTimelineCheck {
    static func main() throws {
        let timeline = try ActiveAudioTimeline(originalDuration: 20, activeRange: AudioRange(start: 3, end: 13))
        precondition(timeline.duration == 10 && timeline.originalTime(forActive: 0) == 3 && timeline.originalTime(forActive: 10) == 13)
        precondition(timeline.activeTime(forOriginal: 8) == 5 && timeline.activeTime(forOriginal: 2) == nil)
        precondition(timeline.originalTime(forActive: -.infinity) == nil && timeline.originalTime(forActive: 10.1) == nil)
        precondition(timeline.intersection(AudioRange(start: 1, end: 5)) == AudioRange(start: 3, end: 5))
        precondition(timeline.intersection(AudioRange(start: 13, end: 15)) == nil)
        do { _ = try ActiveAudioTimeline(originalDuration: 10, activeRange: AudioRange(start: 5, end: 11)); fatalError("invalid trim accepted") } catch ActiveAudioTimeline.TimelineError.invalidRange {}
        print("Active audio timeline checks passed")
    }
}
