import Foundation
@main struct TranscriptImportStoreCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-import-text-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalMeetingRepository(root: root), id = UUID(), audio = UUID(), source = UUID()
        let original = TranscriptRevision(id: UUID(), sourceAudioRevisionID: audio, originalRange: nil, text: "old")
        let note = GeneratedNotes(id: UUID(), transcriptRevisionID: original.id, text: "old note")
        try await store.save(.init(id: id, title: "fixture", createdAt: .now, audio: [.init(id: source, kind: "imported", chunks: [.init(id: UUID(), relativePath: "audio.caf", originalRange: .init(start: 0, end: 20))])], audioRevisionID: audio, transcriptRevisions: [original], notes: [note]))
        let selectionID = try await store.setAudioSelection(meetingID: id, expectedSelectionID: nil, expectedAudioID: audio, range: .init(start: 5, end: 15))
        let timeline = try ActiveAudioTimeline(originalDuration: 20, activeRange: .init(start: 5, end: 15))
        let text = "WEBVTT\n\n00:00:01.000 --> 00:00:02.000\n<v Alex>hello</v>\n"
        let parsed = try TranscriptImport.webVTT(Data(text.utf8), timeline: timeline)
        let importedID = try await store.importTranscript(meetingID: id, expectedAudioID: audio, expectedSelectionID: selectionID, expectedTranscriptID: original.id, imported: parsed)
        let reopened = LocalMeetingRepository(root: root), first = try await reopened.list().first!
        precondition(first.transcriptRevisions.last?.id == importedID && first.transcriptRevisions.last?.origin == .imported && first.transcriptRevisions.last?.segments?.first?.originalRange == .init(start: 6, end: 7))
        precondition(first.transcriptRevisions.last?.segments?.first?.unverifiedSpeakerLabel == "Alex" && first.notes[0].isStale == true)
        do { _ = try await store.importTranscript(meetingID: id, expectedAudioID: audio, expectedSelectionID: nil, expectedTranscriptID: importedID, imported: parsed); fatalError("stale selection accepted") } catch ProcessingError.staleInput {}
        let plain = try TranscriptImport.plain(Data("untimed".utf8))
        _ = try await store.importTranscript(meetingID: id, expectedAudioID: audio, expectedSelectionID: selectionID, expectedTranscriptID: importedID, imported: plain)
        let final = try await reopened.list().first!
        precondition(final.transcriptRevisions.last?.text == "untimed" && final.transcriptRevisions.last?.segments == nil && final.transcriptRevisions.count == 3)
        print("Transcript import persistence checks passed")
    }
}
