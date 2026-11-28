import Foundation

/// Reading-only grouping. Original segment IDs, timings, and editing remain intact.
nonisolated enum TranscriptPassages {
    struct Item: Sendable {
        let index: Int
        let segment: TimedTranscriptSegment
        let speaker: String
    }
    struct Passage: Identifiable, Sendable {
        let items: [Item]
        var id: UUID { items[0].segment.id }
        var first: Item { items[0] }
        var text: String { items.map { $0.segment.text.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: " ") }
    }

    static func group(_ items: [Item], groupUntimed: Bool = false) -> [Passage] {
        var groups: [[Item]] = []
        for item in items {
            if let previous = groups.last?.last, let first = groups.last?.first,
               previous.segment.sourceID != nil, previous.segment.sourceID == item.segment.sourceID,
               previous.speaker == item.speaker,
               canJoin(first: first.segment, previous: previous.segment, next: item.segment, groupUntimed: groupUntimed),
               (!endsSentence(previous.segment.text) || (groups.last?.reduce(0, { $0 + $1.segment.text.split(whereSeparator: \.isWhitespace).count }) ?? 0) < 3),
               (groups.last?.reduce(0, { $0 + $1.segment.text.count }) ?? 0) + item.segment.text.count <= 600 {
                groups[groups.count - 1].append(item)
            } else { groups.append([item]) }
        }
        return groups.map { Passage(items: $0) }
    }

    private static func canJoin(first: TimedTranscriptSegment, previous: TimedTranscriptSegment,
                                next: TimedTranscriptSegment, groupUntimed: Bool) -> Bool {
        if let a = previous.originalRange, let b = next.originalRange, let beginning = first.originalRange {
            return previous.isTimingUncertain != true && next.isTimingUncertain != true
                && b.start >= a.start && b.start - a.end <= 4 && b.start >= a.end - 0.25
                && b.end - beginning.start <= 30
        }
        return groupUntimed && previous.originalRange == nil && next.originalRange == nil
    }

    private static func endsSentence(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'”’»)]}")))
        return trimmed.last.map { ".!?。！？".contains($0) } ?? false
    }
}

/// The native engine commits an append-only UTF-8 prefix, sometimes mid-word.
/// Keep an unfinished word in the preview until the next boundary or finalization.
nonisolated struct LiveTranscriptText {
    private var savedByteCount = 0

    mutating func consume(committed: String, tentative: String, finished: Bool) -> (saved: String, preview: String) {
        let remaining = String(decoding: committed.utf8.dropFirst(savedByteCount), as: UTF8.self)
        let boundary: String.Index
        if finished {
            boundary = remaining.endIndex
        } else if let separator = remaining.lastIndex(where: { $0.isWhitespace || "。！？".contains($0) }) {
            boundary = remaining.index(after: separator)
        } else if remaining.count > 120 {
            // Bound the draft for scripts that do not separate words with spaces.
            boundary = remaining.index(before: remaining.endIndex)
        } else {
            boundary = remaining.startIndex
        }
        let stable = remaining[..<boundary]
        savedByteCount += stable.utf8.count
        return (stable.trimmingCharacters(in: .whitespacesAndNewlines),
                (String(remaining[boundary...]) + tentative).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Break long untimed rows saved by older versions into readable paragraphs.
    static func paragraphs(_ text: String) -> String {
        guard text.count > 600 else { return text }
        var paragraphs: [String] = []
        var paragraph = ""
        for word in text.split(whereSeparator: \.isWhitespace) {
            if !paragraph.isEmpty && paragraph.count + word.count > 450 {
                paragraphs.append(paragraph)
                paragraph = ""
            }
            if !paragraph.isEmpty { paragraph += " " }
            paragraph += word
        }
        if !paragraph.isEmpty { paragraphs.append(paragraph) }
        return paragraphs.joined(separator: "\n\n")
    }
}

/// Hide only a complete, timed cross-source copy in the reading view. The
/// underlying revision stays intact and editing always shows every segment.
nonisolated enum TranscriptCrossSourceDuplicates {
    static func hiddenIDs(_ segments: [TimedTranscriptSegment], preferredSourceIDs: Set<UUID> = []) -> Set<UUID> {
        guard Set(segments.compactMap(\.sourceID)).count > 1 else { return [] }
        func words(_ text: String) -> [String] {
            text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }
        let tokens = segments.map { words($0.text) }
        var hidden = Set<UUID>()
        let order = segments.indices.sorted {
            // Keep a directly timed row before a recovered fragment. For two
            // reliable tracks, application audio is the reference for mic echo.
            let a = segments[$0], b = segments[$1]
            if (a.isTimingUncertain == true) != (b.isTimingUncertain == true) { return a.isTimingUncertain != true }
            let preferredA = a.sourceID.map(preferredSourceIDs.contains) ?? false
            let preferredB = b.sourceID.map(preferredSourceIDs.contains) ?? false
            if preferredA != preferredB { return preferredA }
            return tokens[$0].count == tokens[$1].count ? $0 < $1 : tokens[$0].count > tokens[$1].count
        }
        // Restrict comparisons to overlapping time windows. Long recordings
        // otherwise compare every row with every other row, even hours apart.
        let timed = segments.indices.filter {
            guard let range = segments[$0].originalRange else { return false }
            return !range.start.isNaN && !range.end.isNaN
        }.sorted {
            segments[$0].originalRange!.start < segments[$1].originalRange!.start
        }
        var maxEnds: [Double] = []
        for index in timed {
            maxEnds.append(max(maxEnds.last ?? -.infinity, segments[index].originalRange!.end))
        }
        var rank = [Int](repeating: 0, count: segments.count)
        for (position, index) in order.enumerated() { rank[index] = position }
        func firstIndex(_ predicate: (Int) -> Bool) -> Int {
            var low = 0, high = timed.count
            while low < high {
                let middle = (low + high) / 2
                if predicate(middle) { high = middle } else { low = middle + 1 }
            }
            return low
        }
        for index in order {
            if Task.isCancelled { return [] }
            let segment = segments[index]
            guard let source = segment.sourceID, let range = segment.originalRange,
                  !range.start.isNaN, !range.end.isNaN, !tokens[index].isEmpty else { continue }
            let lower = firstIndex { maxEnds[$0] > range.start - 1 }
            let upper = firstIndex { segments[timed[$0]].originalRange!.start >= range.end + 1 }
            guard lower < upper else { continue }
            let candidates = timed[lower..<upper].sorted { rank[$0] < rank[$1] }
            for otherIndex in candidates where rank[otherIndex] < rank[index] {
                let other = segments[otherIndex]
                guard let otherSource = other.sourceID, !hidden.contains(other.id),
                      let otherRange = other.originalRange,
                      range.start < otherRange.end + 1, otherRange.start < range.end + 1 else { continue }
                let needle = tokens[index], haystack = tokens[otherIndex]
                let closeStart = abs(range.start - otherRange.start) <= 0.5
                // A recovered prefix can repeat a full row on the same track.
                if segment.isTimingUncertain == true, other.isTimingUncertain != true,
                   abs(range.start - otherRange.start) <= 0.15, haystack.count > needle.count,
                   haystack.prefix(needle.count).elementsEqual(needle) {
                    hidden.insert(segment.id); break
                }
                guard source != otherSource else { continue }
                if needle.count < 3 {
                    if closeStart && needle == haystack { hidden.insert(segment.id); break }
                    continue
                }
                // Approximate times alone are not evidence of duplication. A
                // substantial phrase must also match a containing timed row.
                let uncertain = segment.isTimingUncertain == true || other.isTimingUncertain == true
                if uncertain && (!closeStart || range.end > otherRange.end + 1) { continue }
                let exact = haystack.count >= needle.count &&
                    (0...(haystack.count - needle.count)).contains { haystack[$0..<($0 + needle.count)].elementsEqual(needle) }
                let oneExtraWord = needle.count >= 5 && Set(needle).count >= 4 && haystack.count > needle.count &&
                    (0...(haystack.count - needle.count - 1)).contains { start in
                        let window = Array(haystack[start..<(start + needle.count + 1)])
                        return window.indices.contains { skip in
                            window.enumerated().filter { $0.offset != skip }.map(\.element) == needle
                        }
                    }
                let complete = closeStart && abs(range.end - otherRange.end) <= 1
                let similar = complete && similarUtterance(needle, haystack)
                if exact || oneExtraWord || similar {
                    hidden.insert(segment.id); break
                }
            }
        }
        return hidden
    }

    private static func similarUtterance(_ a: [String], _ b: [String]) -> Bool {
        guard min(a.count, b.count) >= 8 else { return false }
        let negations: Set<String> = ["не", "нет", "без", "not", "no", "never", "don", "doesn", "didn", "isn", "wasn", "can", "cannot"]
        func polarity(_ words: [String], comparedTo other: [String]) -> Set<String> {
            Set(words.indices.compactMap { index in
                let word = words[index]
                guard negations.contains(word) else { return nil }
                // Russian recognition may join «не уверен» as «неуверен».
                if word == "не", index + 1 < words.count, other.contains(word + words[index + 1]) { return nil }
                return word
            })
        }
        guard Set(a.filter { $0.contains(where: \.isNumber) }) == Set(b.filter { $0.contains(where: \.isNumber) }),
              polarity(a, comparedTo: b) == polarity(b, comparedTo: a) else { return false }
        // Wider recognition differences require a distinctive verbatim anchor,
        // rather than just a bag of common words from simultaneous speakers.
        let anchored = (0...(a.count - 5)).contains { offset in
            let phrase = Array(a[offset..<(offset + 5)])
            guard Set(phrase).count >= 4, phrase.filter({ $0.count >= 5 }).count >= 2 else { return false }
            return (0...(b.count - 5)).contains { b[$0..<($0 + 5)].elementsEqual(phrase) }
        }
        if anchored {
            // Word splitting errors (e.g. «паскалено» / «паскале на»)
            // inflate word edit distance. Compare letters only after the anchor
            // and substantial-utterance checks, with a bounded error budget.
            let lettersA = Array(a.joined()), lettersB = Array(b.joined())
            let allowance = min(lettersA.count, lettersB.count) * 15 / 100
            if max(lettersA.count, lettersB.count) <= 1200,
               withinEditDistance(lettersA, lettersB, allowance: allowance) { return true }
        }
        return withinEditDistance(a, b, allowance: max(1, min(a.count, b.count) / 10))
    }

    private static func withinEditDistance<T: Equatable>(_ a: [T], _ b: [T], allowance: Int) -> Bool {
        guard abs(a.count - b.count) <= allowance else { return false }
        var previous = Array(0...b.count)
        for (i, word) in a.enumerated() {
            var current = [i + 1] + [Int](repeating: 0, count: b.count)
            for j in b.indices {
                current[j + 1] = min(current[j] + 1, previous[j + 1] + 1,
                                     previous[j] + (word == b[j] ? 0 : 1))
            }
            if current.min()! > allowance { return false }
            previous = current
        }
        return previous[b.count] <= allowance
    }
}

nonisolated struct LiveTranscriptGap: Codable, Equatable, Identifiable, Sendable {
    enum Reason: String, Codable, Sendable { case loading, dropped, unavailable, failed }
    let id: UUID
    let sourceID: UUID
    let range: AudioRange
    let reason: Reason
}

/// Live output is a separate derived artifact. It never replaces original audio
/// or a completed post-meeting transcript revision.
nonisolated struct LiveTranscriptRecord: Codable, Equatable, Sendable {
    let sourceAudioRevisionID: UUID
    var segments: [TimedTranscriptSegment]
    var gaps: [LiveTranscriptGap]
}

protocol LiveTranscriptStore: Sendable {
    func appendLiveFinal(meetingID: UUID, revisionID: UUID, segment: TimedTranscriptSegment) async throws
    func appendLiveGap(meetingID: UUID, revisionID: UUID, gap: LiveTranscriptGap) async throws
}

/// Generation changes and final-result writes are serialized by the same
/// store, so a late callback cannot pass an out-of-date check during a switch.
protocol GenerationAwareLiveTranscriptStore: LiveTranscriptStore {
    func setLiveGeneration(meetingID: UUID, revisionID: UUID, sourceID: UUID, generation: UInt64) async throws
    func appendLiveFinal(meetingID: UUID, revisionID: UUID, segment: TimedTranscriptSegment, generation: UInt64) async throws
}

/// Locale-specific variants such as ru and ru-RU describe the same language.
private nonisolated enum TranscriptTimingLanguage {
    static func matches(_ lhs: String?, _ rhs: String?) -> Bool {
        func primary(_ value: String?) -> Substring? {
            guard let value else { return nil }
            return value.lowercased().replacingOccurrences(of: "_", with: "-").split(separator: "-").first
        }
        guard let a = primary(lhs), let b = primary(rhs), a != "und", b != "und" else { return true }
        return a == b
    }
}

/// Recovers only uniquely matching, source-specific live timestamps. Text alone
/// is not enough to distinguish repeated phrases, so ambiguous matches remain
/// untimed and the original transcript is never modified.
nonisolated enum LiveTranscriptTiming {
    static func resolved(_ segment: TimedTranscriptSegment, revisionID: UUID?, live: LiveTranscriptRecord?) -> TimedTranscriptSegment {
        match(segment, revisionID: revisionID, live: live).segment
    }

    static func match(_ segment: TimedTranscriptSegment, revisionID: UUID?, live: LiveTranscriptRecord?) -> (segment: TimedTranscriptSegment, ambiguous: Bool) {
        guard segment.originalRange == nil, let revisionID, let live,
              revisionID == live.sourceAudioRevisionID, let source = segment.sourceID else { return (segment, false) }
        func words(_ text: String) -> [String] {
            text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }
        let target = words(segment.text)
        guard target.count >= 3 else { return (segment, false) }
        var matches: [(TimedTranscriptSegment, Bool)] = []
        for item in live.segments {
            guard item.sourceID == source, item.isFinal, let range = item.originalRange,
                  range.start.isFinite, range.end.isFinite, range.start >= 0, range.end > range.start else { continue }
            guard TranscriptTimingLanguage.matches(segment.language, item.language) else { continue }
            let candidate = words(item.text)
            if candidate == target {
                matches.append((item, false))
                if matches.count > 1 { return (segment, true) }
                continue
            }
            // A containing utterance supplies an approximate seek point, not word timing.
            guard target.count >= 5, candidate.count > target.count, range.end - range.start <= 60 else { continue }
            for offset in 0...(candidate.count - target.count) where candidate[offset..<(offset + target.count)].elementsEqual(target) {
                matches.append((item, true))
                if matches.count > 1 { return (segment, true) }
            }
        }
        guard matches.count == 1, let (match, approximate) = matches.first else { return (segment, matches.count > 1) }
        return (TimedTranscriptSegment(id: segment.id, text: segment.text, originalRange: match.originalRange,
                                      language: segment.language, sourceID: source, isFinal: segment.isFinal,
                                      isTimingUncertain: approximate || match.isTimingUncertain == true ? true : nil,
                                      unverifiedSpeakerLabel: segment.unverifiedSpeakerLabel), false)
    }
}

/// Recovers an approximate location only when distinctive shared phrases point
/// to one timed segment of the other capture source on the same audio revision.
/// This helps when both tracks contain the same speech, without changing the
/// transcript or pretending the other source supplies word-level timing.
nonisolated enum TranscriptTimingRecovery {
    static func resolved(_ segment: TimedTranscriptSegment, revision: TranscriptRevision,
                         audioRevisionID: UUID?, live: LiveTranscriptRecord?,
                         otherRevisions: [TranscriptRevision] = []) -> TimedTranscriptSegment {
        guard segment.originalRange == nil, let audioRevisionID,
              revision.sourceAudioRevisionID == audioRevisionID else { return segment }
        let liveResult = LiveTranscriptTiming.match(segment, revisionID: revision.sourceAudioRevisionID, live: live)
        let fromLive = liveResult.segment
        guard !liveResult.ambiguous else { return segment }
        guard fromLive.originalRange == nil, let source = segment.sourceID,
              let segments = revision.segments else { return fromLive }
        // An older version may retain the original row timing after a later edit.
        // Only use source-specific matches when all matching versions agree.
        var earlierMatches: [TimedTranscriptSegment] = []
        for other in otherRevisions where other.id != revision.id && other.sourceAudioRevisionID == audioRevisionID {
            guard let candidates = other.segments else { continue }
            let prior = LiveTranscriptRecord(sourceAudioRevisionID: audioRevisionID, segments: candidates, gaps: [])
            let result = LiveTranscriptTiming.match(segment, revisionID: audioRevisionID, live: prior)
            if result.ambiguous { return fromLive }
            if result.segment.originalRange != nil { earlierMatches.append(result.segment) }
        }
        if let first = earlierMatches.first, let firstRange = first.originalRange {
            guard earlierMatches.allSatisfy({ match in
                guard let range = match.originalRange else { return false }
                return abs(range.start - firstRange.start) <= 0.25 && abs(range.end - firstRange.end) <= 0.25
            }) else { return fromLive }
            let uncertain = earlierMatches.contains { $0.isTimingUncertain == true || $0.originalRange != firstRange }
            return TimedTranscriptSegment(id: segment.id, text: segment.text, originalRange: firstRange,
                                          language: segment.language, sourceID: segment.sourceID, isFinal: segment.isFinal,
                                          isTimingUncertain: uncertain ? true : nil, unverifiedSpeakerLabel: segment.unverifiedSpeakerLabel)
        }
        func words(_ text: String) -> [String] {
            text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }
        let target = words(segment.text)
        guard target.count >= 5 else { return fromLive }
        // A regenerated version can divide an old, longer row into several
        // timed rows. Find the earliest distinctive phrase with one consistent
        // location in the same source and recording, preserving the old text.
        let versionCandidates = otherRevisions.filter { $0.id != revision.id && $0.sourceAudioRevisionID == audioRevisionID }
            .flatMap { $0.segments ?? [] }.filter { candidate in
                guard candidate.sourceID == source, candidate.isFinal, let range = candidate.originalRange,
                      range.start.isFinite, range.end.isFinite, range.start >= 0,
                      range.end > range.start, range.end - range.start <= 60 else { return false }
                return TranscriptTimingLanguage.matches(segment.language, candidate.language)
            }.map { (segment: $0, words: words($0.text)) }
        if !versionCandidates.isEmpty {
            for offset in 0...(target.count - 5) {
                let phrase = Array(target[offset..<(offset + 5)])
                guard Set(phrase).count >= 4, phrase.filter({ $0.count >= 5 }).count >= 2 else { continue }
                let matching = versionCandidates.filter { candidate in
                    guard candidate.words.count >= phrase.count else { return false }
                    return (0...(candidate.words.count - phrase.count)).contains { start in
                        candidate.words[start..<(start + phrase.count)].elementsEqual(phrase)
                    }
                }
                guard let first = matching.first?.segment, let range = first.originalRange else { continue }
                guard matching.allSatisfy({ candidate in
                    guard let other = candidate.segment.originalRange else { return false }
                    return abs(other.start - range.start) <= 0.25 && abs(other.end - range.end) <= 0.25
                }) else { return fromLive }
                return TimedTranscriptSegment(id: segment.id, text: segment.text, originalRange: range,
                                              language: segment.language, sourceID: segment.sourceID, isFinal: segment.isFinal,
                                              isTimingUncertain: true, unverifiedSpeakerLabel: segment.unverifiedSpeakerLabel)
            }
        }
        // Different recognitions of the same speech often disagree near a row
        // boundary. Match phrases throughout the row, not just its prefix.
        // Require several distinct words and two longer words to avoid using
        // generic filler as the sole evidence for a seek point.
        var anchors = Set<[String]>()
        for length in 5...min(8, target.count) {
            for offset in 0...(target.count - length) {
                let phrase = Array(target[offset..<(offset + length)])
                if Set(phrase).count >= 4 && phrase.filter({ $0.count >= 5 }).count >= 2 { anchors.insert(phrase) }
            }
        }
        guard !anchors.isEmpty else { return fromLive }
        var matches: [TimedTranscriptSegment] = []
        for candidate in segments {
            guard candidate.id != segment.id, let other = candidate.sourceID, other != source,
                  candidate.isFinal, let range = candidate.originalRange,
                  range.start.isFinite, range.end.isFinite, range.start >= 0,
                  range.end > range.start, range.end - range.start <= 60 else { continue }
            guard TranscriptTimingLanguage.matches(segment.language, candidate.language) else { continue }
            let content = words(candidate.text)
            guard content.count >= 5 else { continue }
            let found = (5...min(8, content.count)).contains { length in
                (0...(content.count - length)).contains { offset in
                    anchors.contains(Array(content[offset..<(offset + length)]))
                }
            }
            if found { matches.append(candidate); if matches.count > 1 { return fromLive } }
        }
        guard let match = matches.first else { return fromLive }
        return TimedTranscriptSegment(id: segment.id, text: segment.text, originalRange: match.originalRange,
                                      language: segment.language, sourceID: segment.sourceID, isFinal: segment.isFinal,
                                      isTimingUncertain: true, unverifiedSpeakerLabel: segment.unverifiedSpeakerLabel)
    }
}

/// In-memory presentation state: each source gets one notice per failure episode.
nonisolated struct LiveTranscriptionNotice {
    private(set) var meetingID: UUID?
    private var deadlines: [UUID: Date] = [:]
    private var dismissed: Set<UUID> = []
    private(set) var visibleSources: Set<UUID> = []

    mutating func update(meetingID: UUID, failedSources: Set<UUID>, now: Date) {
        if self.meetingID != meetingID {
            self = Self()
            self.meetingID = meetingID
        }
        deadlines = deadlines.filter { failedSources.contains($0.key) }
        dismissed.formIntersection(failedSources)
        for source in failedSources where deadlines[source] == nil {
            deadlines[source] = now.addingTimeInterval(8)
        }
        expire(now: now)
    }

    mutating func expire(now: Date) {
        dismissed.formUnion(deadlines.filter { $0.value <= now }.keys)
        visibleSources = Set(deadlines.keys).subtracting(dismissed)
    }

    var nextDeadline: Date? { visibleSources.compactMap { deadlines[$0] }.min() }

    mutating func dismiss() {
        dismissed.formUnion(visibleSources)
        visibleSources = []
    }
}
