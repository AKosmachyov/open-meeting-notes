import Foundation

private enum FixtureError: Error { case disk }
@main struct LiveTranscriptStorageCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-live-store-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let meetingID = UUID(), revision = UUID(), source = UUID()
        let store = try LiveTranscriptSidecarStore(root: root, meetingID: meetingID, revisionID: revision, sourceIDs: [source])
        let final = TimedTranscriptSegment(id: UUID(), text: "fixture", originalRange: .init(start: 1, end: 2), language: nil, sourceID: source)
        let transient = TimedTranscriptSegment(id: UUID(), text: "partial", originalRange: nil, language: nil, sourceID: source, isFinal: false)
        do { try await store.appendLiveFinal(meetingID: meetingID, revisionID: revision, segment: transient); fatalError("transient saved") } catch LiveTranscriptSidecarStore.StoreError.invalidInput { }
        try await store.appendLiveFinal(meetingID: meetingID, revisionID: revision, segment: final)
        try await store.appendLiveFinal(meetingID: meetingID, revisionID: revision, segment: final)
        let gap = LiveTranscriptGap(id: UUID(), sourceID: source, range: .init(start: 2, end: 3), reason: .dropped)
        try await store.appendLiveGap(meetingID: meetingID, revisionID: revision, gap: gap)
        do { try await store.appendLiveGap(meetingID: meetingID, revisionID: UUID(), gap: gap); fatalError("stale revision accepted") } catch LiveTranscriptSidecarStore.StoreError.staleRevision { }
        let bad = LiveTranscriptGap(id: UUID(), sourceID: source, range: .init(start: 4, end: 3), reason: .failed)
        do { try await store.appendLiveGap(meetingID: meetingID, revisionID: revision, gap: bad); fatalError("invalid gap accepted") } catch LiveTranscriptSidecarStore.StoreError.invalidInput { }
        let reopened = try LiveTranscriptSidecarStore(root: root, meetingID: meetingID, revisionID: revision, sourceIDs: [source], create: false)
        let loaded = await reopened.snapshot()
        precondition(loaded.segments == [final] && loaded.gaps == [gap])
        let broken = try LiveTranscriptSidecarStore(root: root, meetingID: meetingID, revisionID: revision, sourceIDs: [source], create: false, beforeCommit: { throw FixtureError.disk })
        do { try await broken.appendLiveGap(meetingID: meetingID, revisionID: revision, gap: .init(id: UUID(), sourceID: source, range: .init(start: 3, end: 4), reason: .failed)); fatalError("disk failure ignored") } catch FixtureError.disk { }
        let after = try LiveTranscriptSidecarStore(root: root, meetingID: meetingID, revisionID: revision, sourceIDs: [source], create: false)
        let afterSnapshot = await after.snapshot()
        precondition(afterSnapshot.gaps == [gap])
        try OwnedAudioDeletion(root: root).remove(meetingID: meetingID, relativeFiles: [])
        do { try await store.appendLiveGap(meetingID: meetingID, revisionID: revision, gap: .init(id: UUID(), sourceID: source, range: .init(start: 3, end: 4), reason: .failed)); fatalError("deleted meeting recreated") } catch { }
        precondition(!FileManager.default.fileExists(atPath: root.appendingPathComponent("audio/\(meetingID.uuidString)").path))
        let unsafeRoot = root.appendingPathComponent("unsafe"), external = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: unsafeRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: unsafeRoot.appendingPathComponent("audio"), withDestinationURL: external)
        do { _ = try LiveTranscriptSidecarStore(root: unsafeRoot, meetingID: meetingID, revisionID: revision, sourceIDs: [source]); fatalError("symlink followed") } catch LiveTranscriptSidecarStore.StoreError.unsafeStorage { }
        let externalEntries = try FileManager.default.contentsOfDirectory(atPath: external.path)
        precondition(externalEntries.isEmpty)
        print("Independent live transcript storage checks passed")
    }
}
