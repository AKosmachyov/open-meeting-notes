import Foundation

/// Removes a repeated prefix at the join between two overlapping recognition
/// windows. This is deliberately conservative: an unmatched or one-word seam
/// is preserved rather than deleting potentially new speech.
nonisolated enum LocalModelTranscriptMerger {
    struct TimedPiece: Equatable {
        let text: String
        let start: Double
        let end: Double
    }
    struct RetainedPiece: Equatable {
        let piece: TimedPiece
        let uncertain: Bool
    }
    struct TimedWord {
        let text: String
        let start: Double
        let end: Double
    }

    /// Only words that the engine places within the overlap are eligible for
    /// removal. If word timing or text alignment is unreliable, keep the seam.
    static func overlapPrefixWordLimit(_ words: [TimedWord], raw: String, overlap: Double) -> Int {
        guard overlap.isFinite, overlap > 0, !words.isEmpty else { return 0 }
        func tokens(_ text: String) -> [String] {
            var result: [String] = []
            text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .byWords) { word, _, _, _ in
                if let word { result.append(word.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))) }
            }
            return result
        }
        let source = tokens(raw)
        var count = 0, previousEnd = 0.0
        for word in words {
            guard word.start.isFinite, word.end.isFinite, word.start >= 0,
                  word.end > word.start, word.start >= previousEnd - 0.001 else { return 0 }
            let normalized = tokens(word.text)
            guard normalized.count == 1, count < source.count, normalized[0] == source[count] else { return 0 }
            if word.end > overlap { break }
            count += 1
            previousEnd = word.end
        }
        return count
    }

    /// Accept engine segments only when they account for the complete output
    /// and carry usable, ordered timing within this audio window.
    static func validatedPieces(_ pieces: [TimedPiece], text: String, duration: Double) -> [TimedPiece]? {
        guard duration.isFinite, duration > 0, !pieces.isEmpty else { return nil }
        func compact(_ value: String) -> String { String(value.filter { !$0.isWhitespace }) }
        guard !compact(text).isEmpty, compact(pieces.map(\.text).joined()) == compact(text) else { return nil }
        var previousEnd = 0.0
        for piece in pieces {
            guard !compact(piece.text).isEmpty, piece.start.isFinite, piece.end.isFinite,
                  piece.start >= 0, piece.start < duration, piece.end > piece.start, piece.end <= duration + 0.25,
                  piece.start >= previousEnd - 0.001 else { return nil }
            previousEnd = piece.end
        }
        return pieces
    }

    /// Make readable rows from word-level timestamps only when joining those
    /// words reproduces the engine text and every word has valid timing.
    static func sentencePieces(_ words: [TimedWord], raw: String, duration: Double) -> [TimedPiece]? {
        func normalizedSpacing(_ value: String) -> String { value.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        let words = words.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let text = words.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !text.isEmpty, text.allSatisfy({ !$0.isEmpty }),
              normalizedSpacing(text.joined(separator: " ")) == normalizedSpacing(raw) else { return nil }
        let individual = zip(words, text).map { TimedPiece(text: $0.1, start: $0.0.start, end: $0.0.end) }
        guard duration.isFinite, duration > 0 else { return nil }
        var previousStart = 0.0, previousEnd = 0.0
        for word in individual {
            guard word.start.isFinite, word.end.isFinite, word.start >= 0, word.start < duration,
                  word.end > word.start, word.end <= duration + 0.25,
                  word.start >= previousStart, word.start >= previousEnd - 0.25 else { return nil }
            previousStart = word.start; previousEnd = max(previousEnd, word.end)
        }
        var result: [TimedPiece] = [], group: [TimedPiece] = []
        func flush() {
            guard let first = group.first, let end = group.map(\.end).max() else { return }
            result.append(TimedPiece(text: group.map(\.text).joined(separator: " "), start: first.start, end: end))
            group.removeAll(keepingCapacity: true)
        }
        for word in individual {
            if let first = group.first, let last = group.last {
                let end = group.map(\.end).max() ?? last.end
                let sentenceEnded = last.text.last.map { ".!?。！？".contains($0) } ?? false
                if word.start >= end && (sentenceEnded || word.start - end >= 0.6 || word.end - first.start > 12) { flush() }
            }
            group.append(word)
        }
        flush()
        return validatedPieces(result, text: raw, duration: duration)
    }

    /// Preserve engine timings after seam deduplication when the remaining
    /// text is an exact suffix. A cut inside a segment keeps that segment's
    /// range as an approximate location; subsequent segments remain exact.
    static func retainedPieces(_ pieces: [TimedPiece], raw: String, retained: String, duration: Double) -> [RetainedPiece]? {
        guard let pieces = validatedPieces(pieces, text: raw, duration: duration) else { return nil }
        func compact(_ value: String) -> String { String(value.filter { !$0.isWhitespace }) }
        let all = compact(raw), suffix = compact(retained)
        guard !suffix.isEmpty, all.hasSuffix(suffix) else { return nil }
        var skip = all.count - suffix.count
        var result: [RetainedPiece] = []
        for piece in pieces {
            let count = compact(piece.text).count
            if skip >= count { skip -= count; continue }
            let partial = skip > 0
            var index = piece.text.startIndex
            while skip > 0 && index < piece.text.endIndex {
                if !piece.text[index].isWhitespace { skip -= 1 }
                index = piece.text.index(after: index)
            }
            let content = String(piece.text[index...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !content.isEmpty else { return nil }
            result.append(RetainedPiece(piece: TimedPiece(text: content, start: piece.start, end: piece.end), uncertain: partial || piece.end > duration))
        }
        guard skip == 0, compact(result.map(\.piece.text).joined()) == suffix else { return nil }
        return result
    }

    static func trimRepeatedPrefix(_ next: String, after previous: String, maxConsumedWords: Int? = nil) -> String {
        struct Word {
            let normalized: String
            let end: String.Index
        }
        func words(_ text: String) -> [Word] {
            var result: [Word] = []
            text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .byWords) { word, range, _, _ in
                guard let word else { return }
                let normalized = word.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                if !normalized.isEmpty { result.append(Word(normalized: normalized, end: range.upperBound)) }
            }
            return result
        }
        let left = words(previous), right = words(next)
        guard left.count >= 2, right.count >= 2 else { return next }
        let maximum = min(32, left.count, right.count)
        for count in stride(from: maximum, through: 2, by: -1) {
            for offset in 0...min(2, right.count - count) {
                if let maxConsumedWords, offset + count > maxConsumedWords { continue }
                let candidate = right.dropFirst(offset).prefix(count)
                if left.suffix(count).map(\.normalized).elementsEqual(candidate.map(\.normalized)) {
                    let remainder = next[right[offset + count - 1].end...]
                    let separators = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
                    return String(remainder.drop { $0.unicodeScalars.allSatisfy(separators.contains) })
                }
            }
        }
        return next
    }
}
