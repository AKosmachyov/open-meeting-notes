import AVFoundation
import Foundation
@main struct MediaRoundTripCheck {
    static func main() async throws {
        guard CommandLine.arguments.count == 2 else { fatalError("synthetic CAF") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-roundtrip-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = LocalMeetingRepository(root: root)
        let deletion = DeleteMeeting(store: repository, cancelAndWait: { _ in }, removeOwnedAudio: { id, paths in try OwnedAudioDeletion(root: root).remove(meetingID: id, relativeFiles: paths) })
        let importer = AudioFileImporter(root: root, repository: repository, deletion: deletion)
        let id = try await importer.run(url: URL(fileURLWithPath: CommandLine.arguments[1])) { _ in }
        let meeting = try await repository.list().first { $0.id == id }!, audio = meeting.audioRevisionID!
        let selection = try await repository.setAudioSelection(meetingID: id, expectedSelectionID: nil, expectedAudioID: audio, range: .init(start: 0.5, end: 2.5))
        let timeline = try ActiveAudioTimeline(originalDuration: 3, activeRange: .init(start: 0.5, end: 2.5))
        let input = Data("WEBVTT\n\n00:00:00.250 --> 00:00:00.750\nSynthetic speech text\n".utf8)
        let parsed = try TranscriptImport.webVTT(input, timeline: timeline)
        _ = try await repository.importTranscript(meetingID: id, expectedAudioID: audio, expectedSelectionID: selection, expectedTranscriptID: nil, imported: parsed)
        let selected = try await repository.list().first { $0.id == id }!
        let text = try TranscriptExport.webVTT(meeting: selected, revision: selected.transcriptRevisions.last!, timeline: timeline)
        let rendered = try await AudioExportRenderer(repository: repository).render(meeting: selected, original: false) { _ in }
        defer { try? FileManager.default.removeItem(at: rendered) }
        let exports = FileManager.default.temporaryDirectory.appendingPathComponent("omn-exports-\(UUID())")
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: exports) }
        let wav = exports.appendingPathComponent("selected.wav"), vtt = exports.appendingPathComponent("selected.vtt")
        try ExportPublisher(root: root).publish(source: rendered, destination: wav); try text.write(to: vtt)
        try await deletion(meetingID: id)
        let exportedFile = try AVAudioFile(forReading: wav); precondition(exportedFile.length == 96_000)
        let importedID = try await importer.run(url: wav) { _ in }
        let newMeeting = try await repository.list().first { $0.id == importedID }!
        let newTimeline = try ActiveAudioTimeline(originalDuration: 2, activeRange: nil)
        let importedText = try TranscriptImport.webVTT(Data(contentsOf: vtt), timeline: newTimeline)
        _ = try await repository.importTranscript(meetingID: importedID, expectedAudioID: newMeeting.audioRevisionID!, expectedSelectionID: nil, expectedTranscriptID: nil, imported: importedText)
        let final = try await LocalMeetingRepository(root: root).list().first { $0.id == importedID }!
        precondition(final.transcriptRevisions.last?.segments?.first?.originalRange == .init(start: 0.25, end: 0.75))
        print("Import, trim, export, deletion and reimport round trip passed")
    }
}
