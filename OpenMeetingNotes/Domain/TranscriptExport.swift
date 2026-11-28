import Foundation

nonisolated enum TranscriptExportError: Error, Equatable { case unavailable, invalidTiming, unalignedSelection, tooLarge }
nonisolated enum TranscriptExport {
    static func plain(revision: TranscriptRevision) throws -> Data {
        guard !revision.text.isEmpty, let data = revision.text.data(using: .utf8), data.count <= TranscriptImport.maximumBytes else { throw TranscriptExportError.unavailable }
        return data
    }
    static func plain(meeting: Meeting, revision: TranscriptRevision, live: LiveTranscriptRecord?) throws -> Data {
        guard let original = revision.segments, !original.isEmpty else { return try plain(revision: revision) }
        let segments = original.map { TranscriptTimingRecovery.resolved($0, revision: revision, audioRevisionID: meeting.audioRevisionID, live: live, otherRevisions: meeting.transcriptRevisions) }
        let hidden = TranscriptCrossSourceDuplicates.hiddenIDs(segments)
        let speakers = TranscriptSpeakerIndex(meeting: meeting)
        let items = segments.enumerated().compactMap { index, segment -> TranscriptPassages.Item? in
            guard !hidden.contains(segment.id) else { return nil }
            return .init(index: index, segment: segment, speaker: speakers.label(for: segment))
        }
        let text = TranscriptPassages.group(items).map { passage in
            let segment = passage.first.segment
            let stamp: String
            if let value = segment.originalRange?.start, value.isFinite {
                let seconds = Int(min(max(0, value + 0.000_001), 3_153_600_000))
                stamp = (segment.isTimingUncertain == true ? "≈" : "") + String(format: "%02d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60)
            } else { stamp = "—" }
            return "[\(stamp)] \(passage.first.speaker): \(passage.text)"
        }.joined(separator: "\n\n")
        guard !text.isEmpty, let data = text.data(using: .utf8), data.count <= TranscriptImport.maximumBytes else { throw TranscriptExportError.unavailable }
        return data
    }
    static func webVTT(meeting: Meeting, revision: TranscriptRevision, timeline: ActiveAudioTimeline) throws -> Data {
        guard revision.sourceAudioRevisionID == meeting.audioRevisionID, let segments = revision.segments, !segments.isEmpty else { throw TranscriptExportError.unavailable }
        var cues: [(Int64, Int64, String)] = []
        let index = TranscriptSpeakerIndex(meeting: meeting)
        for segment in segments {
            guard let range = segment.originalRange,
                  range.start.isFinite, range.end.isFinite, range.end > range.start else { throw TranscriptExportError.invalidTiming }
            guard let clipped = timeline.intersection(range) else { continue }
            guard segment.isTimingUncertain != true else { throw TranscriptExportError.invalidTiming }
            guard clipped == range, let start = timeline.activeTime(forOriginal: range.start),
                  let end = timeline.activeTime(forOriginal: range.end), end <= 3_153_600_000 else { throw TranscriptExportError.unalignedSelection }
            let startMs = Int64((start * 1000).rounded())
            let endMs = min(Int64((end * 1000).rounded()), Int64((min(timeline.duration, 3_153_600_000) * 1000).rounded(.down)))
            guard endMs > startMs else { throw TranscriptExportError.invalidTiming }
            let clean = segment.text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            guard !clean.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !clean.contains("\n\n"), !clean.contains("-->") else { throw TranscriptExportError.invalidTiming }
            let escaped = escape(clean)
            let resolved = index.savedName(for: segment) ?? confirmedName(for: segment, revision: revision, meeting: meeting)
            let safeName = resolved.flatMap { $0.contains("\n") || $0.contains("\r") || $0.contains("-->") ? nil : $0 }
            let text = safeName.map { "<v \(escape($0))>\(escaped)</v>" } ?? escaped
            cues.append((startMs, endMs, text))
        }
        guard !cues.isEmpty, cues.count <= TranscriptImport.maximumCues else { throw TranscriptExportError.unavailable }
        cues.sort { $0.0 < $1.0 }
        var output = "WEBVTT\n\n"
        for cue in cues { output += "\(timestamp(cue.0)) --> \(timestamp(cue.1))\n\(cue.2)\n\n" }
        guard let data = output.data(using: .utf8), data.count <= TranscriptImport.maximumBytes else { throw TranscriptExportError.tooLarge }
        return data
    }
    private static func confirmedName(for segment: TimedTranscriptSegment, revision: TranscriptRevision, meeting: Meeting) -> String? {
        guard let sourceID = segment.sourceID, let range = segment.originalRange, let diarization = meeting.diarizationRevisions?.last,
              diarization.sourceAudioRevisionID == meeting.audioRevisionID,
              let correction = meeting.speakerCorrections?.last(where: { $0.diarizationRevisionID == diarization.id }),
              correction.transcriptRevisionID == revision.id, revision.id == meeting.transcriptRevisions.last?.id,
              correction.audioSelectionRevisionID == meeting.audioSelection?.id else { return nil }
        let overlapping = diarization.turns.filter { $0.sourceID == sourceID && $0.originalRange.start < range.end && $0.originalRange.end > range.start }
        guard !overlapping.isEmpty else { return nil }
        let labels = overlapping.compactMap { turn in correction.assignments.first(where: { $0.turnID == turn.id })?.speakerID }
        guard labels.count == overlapping.count, Set(labels).count == 1,
              overlapping.contains(where: { $0.originalRange.start <= range.start && $0.originalRange.end >= range.end }),
              let id = labels.first else { return nil }
        guard let name = correction.labels.first(where: { $0.id == id })?.confirmedName,
              !name.contains("\n"), !name.contains("\r"), !name.contains("-->") else { return nil }
        return name
    }
    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
    private static func timestamp(_ ms: Int64) -> String {
        return String(format: "%02lld:%02lld:%02lld.%03lld", ms / 3_600_000, (ms / 60_000) % 60, (ms / 1000) % 60, ms % 1000)
    }
}
