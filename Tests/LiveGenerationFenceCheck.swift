import Foundation

@main struct LiveGenerationFenceCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-generation-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = UUID(), revision = UUID(), one = UUID(), two = UUID()
        let store = try LiveTranscriptSidecarStore(root: root, meetingID: meeting, revisionID: revision, sourceIDs: [one, two])
        func result(_ text: String, _ source: UUID) -> TimedTranscriptSegment {
            .init(id: UUID(), text: text, originalRange: nil, language: nil, sourceID: source)
        }
        try await store.setLiveGeneration(meetingID: meeting, revisionID: revision, sourceID: one, generation: 1)
        try await store.setLiveGeneration(meetingID: meeting, revisionID: revision, sourceID: two, generation: 1)
        let before = result("before", one), independent = result("other source", two)
        try await store.appendLiveFinal(meetingID: meeting, revisionID: revision, segment: before, generation: 1)
        try await store.setLiveGeneration(meetingID: meeting, revisionID: revision, sourceID: one, generation: 2)
        do { try await store.appendLiveFinal(meetingID: meeting, revisionID: revision, segment: result("stale", one), generation: 1); fatalError("stale callback accepted") } catch LiveTranscriptSidecarStore.StoreError.staleGeneration { }
        do { try await store.setLiveGeneration(meetingID: meeting, revisionID: revision, sourceID: one, generation: 1); fatalError("generation moved backwards") } catch LiveTranscriptSidecarStore.StoreError.staleGeneration { }
        do { try await store.appendLiveFinal(meetingID: meeting, revisionID: revision, segment: result("unfenced stale", one)); fatalError("unfenced callback accepted") } catch LiveTranscriptSidecarStore.StoreError.staleGeneration { }
        try await store.appendLiveFinal(meetingID: meeting, revisionID: revision, segment: independent, generation: 1)
        let after = result("after", one)
        try await store.appendLiveFinal(meetingID: meeting, revisionID: revision, segment: after, generation: 2)
        let saved = await store.snapshot()
        precondition(saved.segments == [before, independent, after])
        let reopened = try LiveTranscriptSidecarStore(root: root, meetingID: meeting, revisionID: revision, sourceIDs: [one, two], create: false)
        let restored = await reopened.snapshot()
        precondition(restored.segments == saved.segments)
        print("Per-source generation fence checks passed")
    }
}
