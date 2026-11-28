import Foundation

@main struct RecordingRecoveryPlanCheck {
    static func main() throws {
        let source = UUID(), revision = UUID(), good = UUID(), missing = UUID(), bad = UUID()
        let chunks = [good, missing, bad].enumerated().map { index, id in
            AudioChunk(id: id, relativePath: "a/b/\(id).caf", originalRange: AudioRange(start: Double(index), end: Double(index + 1)))
        }
        var meeting = Meeting(id: UUID(), title: "Test", createdAt: .now,
                              audio: [AudioSource(id: source, kind: "microphone", chunks: chunks)], audioRevisionID: revision,
                              recordingSession: RecordingSessionMetadata(state: .recording, activeDuration: 0))
        let inputs: [UUID: RecoveryChunkAvailability] = [good: .readable, missing: .missing, bad: .corrupt]
        let plan = try RecordingRecoveryPlan.make(meeting: meeting, availability: inputs)!
        precondition(plan.durableEnd == 1 && plan.readableChunkIDs == [good] && plan.unavailable.count == 2)
        precondition(plan.unavailable[0].sourceID == source && plan.unavailable[0].range.start == 1 && plan.unavailable[0].reason == .missing)
        let repeated = try RecordingRecoveryPlan.make(meeting: meeting, availability: inputs)
        precondition(repeated == plan)
        do { _ = try RecordingRecoveryPlan.make(meeting: meeting, availability: [good: .readable]); fatalError("Incomplete validation accepted") }
        catch RecordingRecoveryPlan.PlanError.incompleteValidation {}
        meeting.recordingSession = RecordingSessionMetadata(state: .finished, activeDuration: 3)
        let finished = try RecordingRecoveryPlan.make(meeting: meeting, availability: [:])
        precondition(finished == nil)
        print("Recording recovery planning checks passed")
    }
}
