import Foundation

nonisolated enum TranscriptImportError: Error, Equatable { case tooLarge, invalidUTF8, invalidFormat, invalidTiming, unsupportedFeature }
nonisolated struct ImportedTranscript: Equatable, Sendable {
    let text: String
    let segments: [TimedTranscriptSegment]?
}
protocol TranscriptFileReading: Sendable {
    func read(_ url: URL) async throws -> Data
}
protocol TranscriptImportStore: MeetingRepository, Sendable {
    func importTranscript(meetingID: UUID, expectedAudioID: UUID, expectedSelectionID: UUID?, expectedTranscriptID: UUID?, imported: ImportedTranscript) async throws -> UUID
}
nonisolated enum TranscriptImport {
    static let maximumBytes = 20 * 1024 * 1024
    static let maximumCues = 100_000
    static func plain(_ data: Data) throws -> ImportedTranscript {
        let text = try utf8(data)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw TranscriptImportError.invalidFormat }
        return .init(text: text, segments: nil)
    }
    static func webVTT(_ data: Data, timeline: ActiveAudioTimeline) throws -> ImportedTranscript {
        let normalized = try utf8(data).replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        guard let header = lines.first, header == "WEBVTT" || header.hasPrefix("WEBVTT "), lines.count > 1, lines[1].isEmpty else { throw TranscriptImportError.invalidFormat }
        var index = 2, lastStart = -1.0, output: [TimedTranscriptSegment] = []
        while index < lines.count {
            while index < lines.count && lines[index].isEmpty { index += 1 }
            if index >= lines.count { break }
            guard !lines[index].hasPrefix("NOTE"), !lines[index].hasPrefix("STYLE"), !lines[index].hasPrefix("REGION") else { throw TranscriptImportError.unsupportedFeature }
            if !lines[index].contains("-->") { index += 1; guard index < lines.count else { throw TranscriptImportError.invalidFormat } }
            let timing = lines[index].components(separatedBy: "-->")
            guard timing.count == 2 else { throw TranscriptImportError.invalidFormat }
            let start = try timestamp(timing[0].trimmingCharacters(in: .whitespaces))
            let end = try timestamp(timing[1].trimmingCharacters(in: .whitespaces))
            guard start >= lastStart, end > start, let originalStart = timeline.originalTime(forActive: start),
                  let originalEnd = timeline.originalTime(forActive: end) else { throw TranscriptImportError.invalidTiming }
            lastStart = start; index += 1
            var payload: [String] = []
            while index < lines.count && !lines[index].isEmpty { payload.append(lines[index]); index += 1 }
            guard !payload.isEmpty, output.count < maximumCues else { throw TranscriptImportError.invalidFormat }
            var raw = payload.joined(separator: "\n"), label: String?
            if raw.hasPrefix("<v ") {
                guard let close = raw.firstIndex(of: ">"), raw.hasSuffix("</v>") else { throw TranscriptImportError.unsupportedFeature }
                let candidate = String(raw[raw.index(raw.startIndex, offsetBy: 3)..<close]).trimmingCharacters(in: .whitespaces)
                guard !candidate.isEmpty, candidate.count <= 200 else { throw TranscriptImportError.invalidFormat }
                label = try decodeText(candidate)
                raw = String(raw[raw.index(after: close)..<raw.index(raw.endIndex, offsetBy: -4)])
            }
            let text = try decodeText(raw)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw TranscriptImportError.invalidFormat }
            output.append(.init(id: UUID(), text: text, originalRange: .init(start: originalStart, end: originalEnd), language: nil, unverifiedSpeakerLabel: label))
        }
        guard !output.isEmpty else { throw TranscriptImportError.invalidFormat }
        return .init(text: output.map(\.text).joined(separator: " "), segments: output)
    }
    private static func utf8(_ data: Data) throws -> String {
        guard data.count <= maximumBytes else { throw TranscriptImportError.tooLarge }
        guard var text = String(data: data, encoding: .utf8), !text.contains("\0") else { throw TranscriptImportError.invalidUTF8 }
        if text.first == "\u{feff}" { text.removeFirst() }
        return text
    }
    private static func timestamp(_ text: String) throws -> Double {
        let pieces = text.split(separator: ":", omittingEmptySubsequences: false)
        guard pieces.count == 2 || pieces.count == 3 else { throw TranscriptImportError.invalidTiming }
        let minutes = pieces[pieces.count - 2], seconds = pieces.last!.split(separator: ".", omittingEmptySubsequences: false)
        let hours = pieces.count == 3 ? pieces[0] : Substring("0")
        func digits(_ value: Substring) -> Bool { !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) } }
        guard minutes.count == 2, digits(minutes), seconds.count == 2, seconds[0].count == 2, seconds[1].count == 3,
              digits(seconds[0]), digits(seconds[1]), digits(hours), (pieces.count == 2 || hours.count >= 2),
              let h = Int(hours), let m = Int(minutes), let s = Int(seconds[0]), let ms = Int(seconds[1]),
              h <= 100_000, m < 60, s < 60 else { throw TranscriptImportError.invalidTiming }
        return Double(h * 3600 + m * 60 + s) + Double(ms) / 1000
    }
    private static func decodeText(_ value: String) throws -> String {
        guard !value.contains("<"), !value.contains(">"), !value.contains("-->") else { throw TranscriptImportError.unsupportedFeature }
        var result = "", rest = value[...]
        let entities = ["&amp;": "&", "&lt;": "<", "&gt;": ">", "&nbsp;": "\u{a0}", "&lrm;": "\u{200e}", "&rlm;": "\u{200f}"]
        while let amp = rest.firstIndex(of: "&") {
            result += rest[..<amp]; let tail = rest[amp...]
            guard let entity = entities.first(where: { tail.hasPrefix($0.key) }) else { throw TranscriptImportError.unsupportedFeature }
            result += entity.value; rest = tail.dropFirst(entity.key.count)
        }
        result += rest
        return result
    }
}
