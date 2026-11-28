import Foundation

/// Joins at a unique, time-aligned word sequence, even when an engine groups
/// those words into different finalized segments after a restart. If the words
/// cannot be matched safely, callers must offer a full restart.
nonisolated enum TranscriptOverlapReconciler {
    enum ReconciliationError: Error, Equatable { case invalidSegments, ambiguousBoundary }
    static let overlapSeconds = 5.0
    private static let timingTolerance = 0.75

    static func restartTime(for segments: [TimedTranscriptSegment], checkpoint: Double, sourceStart: Double) throws -> Double {
        guard checkpoint.isFinite, sourceStart.isFinite, checkpoint >= sourceStart,
              segments.allSatisfy({ $0.originalRange != nil && $0.isFinal }) else { throw ReconciliationError.invalidSegments }
        let desired = max(sourceStart, checkpoint - overlapSeconds)
        let crossing = segments.compactMap(\.originalRange).filter { $0.start < desired && $0.end > desired }.map(\.start).min()
        return max(sourceStart, min(desired, crossing ?? desired))
    }

    private struct Word {
        let normalized: String
        let segmentIndex: Int
        let range: Range<String.Index>
        let time: AudioRange
        let language: String?
    }

    static func reconcile(saved: [TimedTranscriptSegment], resumed: [TimedTranscriptSegment], restartTime: Double,
                          checkpoint: Double, sourceID: UUID) throws -> [TimedTranscriptSegment] {
        func valid(_ input: [TimedTranscriptSegment]) -> Bool {
            input.allSatisfy { segment in
                guard segment.isFinal, segment.sourceID == sourceID, let r = segment.originalRange else { return false }
                return r.start.isFinite && r.end.isFinite && r.start >= 0 && r.end >= r.start
            } && zip(input, input.dropFirst()).allSatisfy { $0.originalRange!.start <= $1.originalRange!.start }
        }
        guard restartTime.isFinite, checkpoint.isFinite, checkpoint >= restartTime,
              valid(saved), valid(resumed), !saved.isEmpty else { throw ReconciliationError.invalidSegments }
        func words(_ segments: [TimedTranscriptSegment]) -> [Word] {
            var result: [Word] = []
            for (index, segment) in segments.enumerated() {
                segment.text.enumerateSubstrings(in: segment.text.startIndex..<segment.text.endIndex, options: .byWords) { text, range, _, _ in
                    guard let text else { return }
                    let normalized = text.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                    if !normalized.isEmpty { result.append(Word(normalized: normalized, segmentIndex: index, range: range, time: segment.originalRange!, language: segment.language?.lowercased())) }
                }
            }
            return result
        }
        let oldWords = words(saved), newWords = words(resumed)
        // The anchor must include the final saved segment; otherwise an earlier
        // match could conceal omitted words at the interruption boundary.
        guard let last = oldWords.last, last.segmentIndex == saved.count - 1,
              last.time.end <= checkpoint else { throw ReconciliationError.ambiguousBoundary }
        let overlap = oldWords.filter { $0.time.end > restartTime }
        let anchor = Array(overlap.suffix(4))
        guard !anchor.isEmpty, newWords.count >= anchor.count else { throw ReconciliationError.ambiguousBoundary }
        var matches: [Int] = []
        for offset in 0...(newWords.count - anchor.count) {
            let candidate = newWords[offset..<(offset + anchor.count)]
            if zip(anchor, candidate).allSatisfy({ old, fresh in
                old.normalized == fresh.normalized && old.language == fresh.language &&
                old.time.start <= fresh.time.end + timingTolerance && fresh.time.start <= old.time.end + timingTolerance
            }) { matches.append(offset) }
        }
        guard matches.count == 1, let match = matches.first else { throw ReconciliationError.ambiguousBoundary }
        let nextWordIndex = match + anchor.count
        guard nextWordIndex < newWords.count else { return saved }
        let lastMatched = newWords[nextWordIndex - 1], nextWord = newWords[nextWordIndex]
        var output = saved
        if lastMatched.segmentIndex == nextWord.segmentIndex {
            // The engine has no word timestamp for the remainder. Keep an
            // approximate interval for ordering and explicitly mark it uncertain.
            let segment = resumed[nextWord.segmentIndex]
            let text = String(segment.text[nextWord.range.lowerBound...])
            let original = segment.originalRange!
            let approximateStart = min(original.end, max(original.start, checkpoint))
            output.append(TimedTranscriptSegment(id: UUID(), text: text,
                originalRange: AudioRange(start: approximateStart, end: original.end),
                language: segment.language, sourceID: segment.sourceID, isTimingUncertain: true))
            output += resumed.dropFirst(nextWord.segmentIndex + 1)
        } else {
            guard nextWord.time.start >= last.time.start else { throw ReconciliationError.ambiguousBoundary }
            output += resumed.dropFirst(nextWord.segmentIndex)
        }
        return output
    }
}
