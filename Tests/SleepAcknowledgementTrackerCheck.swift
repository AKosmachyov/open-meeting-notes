import Foundation

@main struct SleepAcknowledgementTrackerCheck {
    static func main() {
        var tracker = SleepAcknowledgementTracker()
        let first = tracker.begin(42)!
        precondition(tracker.begin(42) == nil, "Duplicate event must not launch another stop")
        precondition(tracker.finish(42, generation: first))
        let later = tracker.begin(42)!
        precondition(!tracker.finish(42, generation: first), "An old timeout must not acknowledge a new sleep")
        precondition(tracker.finish(42, generation: later))
        precondition(!tracker.finish(42, generation: later), "Each event must be acknowledged once")
        let pendingA = tracker.begin(17)!, pendingB = tracker.begin(18)!
        precondition(Set(tracker.drain()) == [17, 18], "Unregister must release outstanding requests")
        precondition(!tracker.finish(17, generation: pendingA) && !tracker.finish(18, generation: pendingB))
        precondition(tracker.drain().isEmpty)
        print("Sleep acknowledgement tracker checks passed")
    }
}
