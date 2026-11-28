import Foundation

@main struct PlaybackPlanCheck {
    static func main() throws {
        let source = UUID()
        let chunks = [AudioChunk(id: UUID(), relativePath: "a.caf", originalRange: AudioRange(start: 1, end: 4)),
                      AudioChunk(id: UUID(), relativePath: "b.caf", originalRange: AudioRange(start: 7, end: 11))]
        let meeting = Meeting(id: UUID(), title: "Fixture", createdAt: .now,
                              audio: [AudioSource(id: source, kind: "microphone", chunks: chunks)],
                              activeRange: AudioRange(start: 2, end: 10))
        let plan = try PlaybackPlan(meeting: meeting, sourceID: source)
        precondition(plan.timeline.duration == 8 && plan.segments.count == 2)
        precondition(plan.segments[0].start == 0 && plan.segments[0].sourceOffset == 1 && plan.segments[0].duration == 2)
        precondition(plan.segments[1].start == 5 && plan.segments[1].sourceOffset == 0 && plan.segments[1].duration == 3)
        var mixed = meeting
        let other = UUID()
        mixed.audio.append(AudioSource(id: other, kind: "application", chunks: [AudioChunk(id: UUID(), relativePath: "other.caf", originalRange: AudioRange(start: 2, end: 6))]))
        let both = try PlaybackPlan(meeting: mixed, sourceID: nil)
        precondition(both.segments.count == 3 && both.segments.filter { $0.start == 0 }.count == 2)
        precondition(Set(both.segments.map(\.sourceID)) == Set([source, other]))
        do { _ = try PlaybackPlan(meeting: meeting, sourceID: UUID()); fatalError("missing source accepted") } catch PlaybackPlan.PlanError.invalidChunks {}
        print("Playback plan checks passed")
    }
}
