import Foundation
@main struct TranscriptOverlapReconcilerCheck {
    static func main() throws {
        let source = UUID()
        func segment(_ text: String, _ start: Double, _ end: Double) -> TimedTranscriptSegment {
            .init(id: UUID(), text: text, originalRange: .init(start: start, end: end), language: "en-US", sourceID: source)
        }
        let old = [segment("We started.", 0, 2), segment("Yes, yes.", 3, 4), segment("Yes, yes.", 7, 8)]
        let incoming = [segment("yes yes", 3.1, 4.1), segment("Yes, yes!", 7.1, 8.1), segment("And finished.", 9, 10)]
        let start = try TranscriptOverlapReconciler.restartTime(for: old, checkpoint: 8, sourceStart: 0)
        precondition(start == 3)
        let combined = try TranscriptOverlapReconciler.reconcile(saved: old, resumed: incoming, restartTime: start, checkpoint: 8, sourceID: source)
        precondition(combined.map(\.text) == ["We started.", "Yes, yes.", "Yes, yes.", "And finished."])
        let groupedOld = [segment("we should", 1, 2), segment("finish this", 2, 3)]
        let groupedNew = [segment("we", 1, 1.3), segment("should finish", 1.3, 2.5), segment("this today.", 2.5, 3.5)]
        let regrouped = try TranscriptOverlapReconciler.reconcile(saved: groupedOld, resumed: groupedNew, restartTime: 0, checkpoint: 3, sourceID: source)
        precondition(regrouped.map(\.text) == ["we should", "finish this", "today."] && regrouped.last?.isTimingUncertain == true)
        let silence = [segment("Before silence.", 0, 1), segment("After silence.", 10, 11)]
        let quietResume = [segment("Before silence.", 0.1, 1.1), segment("After silence.", 10, 11)]
        let quiet = try TranscriptOverlapReconciler.reconcile(saved: [silence[0]], resumed: quietResume, restartTime: 0, checkpoint: 1, sourceID: source)
        precondition(quiet.map(\.text) == ["Before silence.", "After silence."])
        let crossing = [segment("A long sentence.", 1, 7)]
        let crossingStart = try TranscriptOverlapReconciler.restartTime(for: crossing, checkpoint: 7, sourceStart: 0)
        precondition(crossingStart == 1)
        do {
            _ = try TranscriptOverlapReconciler.reconcile(saved: old, resumed: [segment("different", 7, 8)], restartTime: start, checkpoint: 8, sourceID: source)
            fatalError("unmatched text accepted")
        } catch TranscriptOverlapReconciler.ReconciliationError.ambiguousBoundary {}
        do {
            _ = try TranscriptOverlapReconciler.reconcile(saved: old, resumed: [segment("Yes, yes.", 3, 4)], restartTime: start, checkpoint: 8, sourceID: source)
            fatalError("later saved sentence was dropped")
        } catch TranscriptOverlapReconciler.ReconciliationError.ambiguousBoundary {}
        let anotherSource = UUID()
        let wrong = TimedTranscriptSegment(id: UUID(), text: "Yes, yes.", originalRange: .init(start: 7, end: 8), language: "en-US", sourceID: anotherSource)
        do {
            _ = try TranscriptOverlapReconciler.reconcile(saved: old, resumed: [wrong], restartTime: start, checkpoint: 8, sourceID: source)
            fatalError("wrong source accepted")
        } catch TranscriptOverlapReconciler.ReconciliationError.invalidSegments {}
        print("Transcript overlap reconciliation checks passed")
    }
}
