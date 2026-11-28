import Foundation

@main struct RecordingCallbackMetricsCheck {
    static func main() {
        let metrics = RecordingCallbackMetrics()
        metrics.record(start: 100, end: 110, budget: 20)
        metrics.record(start: 200, end: 250, budget: 20)
        metrics.record(start: 300, end: 320, budget: nil)
        metrics.record(start: 400, end: 390, budget: 1)
        let report = metrics.report()
        precondition(report == RecordingCallbackReport(callbacks: 4, maxNanoseconds: 50, deadlineOverruns: 1))
        print("Recording callback metric checks passed")
    }
}
