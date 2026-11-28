import Foundation
@main struct TranscriptExportCheck {
    static func main() throws {
        let audio = UUID(), source = UUID(), range = AudioRange(start: 5, end: 15)
        let timeline = try ActiveAudioTimeline(originalDuration: 20, activeRange: range)
        let parts = [TimedTranscriptSegment(id: UUID(), text: "A & B", originalRange: .init(start: 6, end: 8), language: nil, sourceID: source),
                     TimedTranscriptSegment(id: UUID(), text: "Other", originalRange: .init(start: 7, end: 9), language: nil, sourceID: source)]
        let revision = TranscriptRevision(id: UUID(), sourceAudioRevisionID: audio, originalRange: range, text: "A & B Other", segments: parts)
        let meeting = Meeting(id: UUID(), title: "fixture", createdAt: .now, audioRevisionID: audio, activeRange: range, transcriptRevisions: [revision])
        let data = try TranscriptExport.webVTT(meeting: meeting, revision: revision, timeline: timeline)
        let parsed = try TranscriptImport.webVTT(data, timeline: timeline)
        precondition(parsed.segments?.map(\.text) == parts.map(\.text) && parsed.segments?.map(\.originalRange) == parts.map(\.originalRange))
        let plain = try TranscriptExport.plain(revision: revision); precondition(String(data: plain, encoding: .utf8) == revision.text)
        let formatted = try TranscriptExport.plain(meeting: meeting, revision: revision, live: nil)
        let output = String(decoding: formatted, as: UTF8.self)
        precondition(output.contains("[00:00:06]") && output.contains("A & B") && output.contains("[00:00:07]") && output.contains("Other"))
        let clipped = TranscriptRevision(id: UUID(), sourceAudioRevisionID: audio, originalRange: nil, text: "clipped", segments: [.init(id: UUID(), text: "clipped", originalRange: .init(start: 4, end: 6), language: nil)])
        do { _ = try TranscriptExport.webVTT(meeting: meeting, revision: clipped, timeline: timeline); fatalError("partial cue accepted") } catch TranscriptExportError.unalignedSelection {}
        let uncertain = TranscriptRevision(id: UUID(), sourceAudioRevisionID: audio, originalRange: range, text: "uncertain", segments: [.init(id: UUID(), text: "uncertain", originalRange: .init(start: 6, end: 7), language: nil, isTimingUncertain: true)])
        do { _ = try TranscriptExport.webVTT(meeting: meeting, revision: uncertain, timeline: timeline); fatalError("uncertain cue accepted") } catch TranscriptExportError.invalidTiming {}
        print("Transcript export checks passed")
    }
}
