import Foundation

/// Index the turns once per diarization revision instead of sorting and scanning
/// the entire revision for every transcript row.
nonisolated struct TranscriptSpeakerIndex: Sendable {
    private struct Entry: Sendable {
        let turn: SpeakerTurn
        let order: Int
        let maxEnd: Double
    }
    private var sources: [UUID: [Entry]] = [:]
    private var numbers: [UUID: Int] = [:]
    private var names: [UUID: String] = [:]
    private var assignments: [UUID: SpeakerAssignment] = [:]
    private var microphones: Set<UUID> = []
    private var diarizationID: UUID?
    private var manualNames: [MeetingSpeakerName] = []
    private var recognized: [RecognizedPerson] = []
    private var resolvesSavedNames = false
    private var manuallyNamedSegments: Set<UUID> = []
    private var editedSpeakerSegments: Set<UUID> = []

    init(meeting: Meeting, requireCurrentSelection: Bool = true) {
        self.init(revision: meeting.diarizationRevisions?.last, audioID: meeting.audioRevisionID,
                  corrections: meeting.speakerCorrections, audio: meeting.audio)
        resolvesSavedNames = true
        manualNames = (meeting.speakerNames ?? []).filter { $0.audioRevisionID == meeting.audioRevisionID }
        var cursor = meeting.transcriptRevisions.last
        var visited: Set<UUID> = []
        while let revision = cursor, visited.insert(revision.id).inserted {
            if revision.origin == .imported {
                manuallyNamedSegments.formUnion((revision.segments ?? []).filter { $0.unverifiedSpeakerLabel != nil }.map(\.id))
            }
            guard revision.origin == .manual, let parent = meeting.transcriptRevisions.first(where: { $0.id == revision.parentRevisionID }) else { break }
            let previous = Dictionary((parent.segments ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for segment in revision.segments ?? [] where segment.unverifiedSpeakerLabel != previous[segment.id]?.unverifiedSpeakerLabel {
                manuallyNamedSegments.insert(segment.id)
                editedSpeakerSegments.insert(segment.id)
            }
            cursor = parent
        }
        if let work = meeting.speakerRecognitionSnapshot ?? meeting.speakerRecognition,
           work.state == .completed, work.key.matchesDisplayInput(meeting, requireCurrentSelection: requireCurrentSelection) {
            recognized = work.assignments
        }
    }

    init(revision: DiarizationRevision?, audioID: UUID?, corrections: [SpeakerCorrectionRevision]?, audio: [AudioSource]) {
        microphones = Set(audio.filter { $0.kind == "microphone" }.map(\.id))
        guard let revision, revision.sourceAudioRevisionID == audioID else { return }
        diarizationID = revision.id
        let sorted = revision.turns.enumerated().sorted {
            $0.element.originalRange.start < $1.element.originalRange.start
        }
        var turnsBySource: [UUID: [(Int, SpeakerTurn)]] = [:]
        for (order, turn) in sorted {
            if let speaker = turn.speakerID {
                if numbers[speaker] == nil { numbers[speaker] = numbers.count + 1 }
                turnsBySource[turn.sourceID, default: []].append((order, turn))
            }
        }
        for (source, turns) in turnsBySource {
            var maxEnd = -Double.infinity
            sources[source] = turns.map { order, turn in
                maxEnd = max(maxEnd, turn.originalRange.end)
                return Entry(turn: turn, order: order, maxEnd: maxEnd)
            }
        }
        if let correction = corrections?.last(where: { $0.diarizationRevisionID == revision.id }) {
            for assignment in correction.assignments where assignments[assignment.turnID] == nil {
                assignments[assignment.turnID] = assignment
            }
            for label in correction.labels where names[label.id] == nil { names[label.id] = label.confirmedName }
        }
    }

    struct SpeakerRow: Identifiable, Sendable {
        enum ID: Hashable, Sendable { case person(UUID), reference(MeetingSpeakerReference), segment(UUID) }
        let id: ID
        var references: [MeetingSpeakerReference]
        var reference: MeetingSpeakerReference { references[0] }
        let personID: UUID?
        let label: String
        var segments: [TimedTranscriptSegment]
    }

    /// Keep speakers in first-appearance order, independent of their names.
    func speakerRows(in segments: [TimedTranscriptSegment], hiddenIDs: Set<UUID> = []) -> [SpeakerRow] {
        var rows: [SpeakerRow] = []
        var positions: [SpeakerRow.ID: Int] = [:]
        for segment in segments {
            let label = label(for: segment)
            let reference = reference(for: segment)
            let named = manualNames.contains { $0.reference == reference } || recognized.contains { $0.reference == reference }
            guard reference.speakerID != nil || segment.unverifiedSpeakerLabel != nil || named else { continue }
            let personID = manualNames.last(where: { $0.reference == reference })?.personID
                ?? (manuallyNamedSegments.contains(segment.id) || reference.speakerID.flatMap({ names[$0] }) != nil
                    ? nil : recognized.first(where: { $0.reference == reference })?.personID)
            let id = personID.map(SpeakerRow.ID.person) ?? .reference(reference)
            if let position = positions[id] {
                if !hiddenIDs.contains(segment.id) { rows[position].segments.append(segment) }
                if !rows[position].references.contains(reference) { rows[position].references.append(reference) }
            } else {
                positions[id] = rows.count
                let rowID = personID.map(SpeakerRow.ID.person) ?? .segment(segment.id)
                rows.append(SpeakerRow(id: rowID, references: [reference], personID: personID, label: label, segments: hiddenIDs.contains(segment.id) ? [] : [segment]))
            }
        }
        return rows.filter { !$0.segments.isEmpty }
    }

    func reference(for segment: TimedTranscriptSegment) -> MeetingSpeakerReference {
        // Explicit transcript names belong to the named speech, not a model's
        // temporary cluster. Re-detection can split or renumber those clusters.
        if manuallyNamedSegments.contains(segment.id), let name = segment.unverifiedSpeakerLabel {
            return .init(sourceID: segment.sourceID, providerLabel: name)
        }
        if let turn = bestTurn(for: segment) {
            let id = assignments[turn.id].map(\.speakerID) ?? turn.speakerID
            if let id { return .init(sourceID: turn.sourceID, diarizationID: diarizationID, speakerID: id) }
        }
        return .init(sourceID: segment.sourceID, providerLabel: segment.unverifiedSpeakerLabel,
                     segmentID: segment.unverifiedSpeakerLabel == nil ? segment.id : nil)
    }

    func isManuallyNamed(_ segment: TimedTranscriptSegment) -> Bool {
        editedSpeakerSegments.contains(segment.id)
    }

    func label(for segment: TimedTranscriptSegment) -> String {
        if !resolvesSavedNames, let label = segment.unverifiedSpeakerLabel { return label }
        let reference = reference(for: segment)
        if let manual = manualNames.last(where: { $0.reference == reference }) { return manual.name }
        if manuallyNamedSegments.contains(segment.id), let label = segment.unverifiedSpeakerLabel { return label }
        if let id = reference.speakerID, let name = names[id] { return name }
        if let match = recognized.first(where: { $0.reference == reference }) { return match.name }
        if let label = segment.unverifiedSpeakerLabel { return label }
        if let id = reference.speakerID, let number = numbers[id] { return "Speaker \(number)" }
        if bestTurn(for: segment) != nil { return "Unknown speaker" }
        return segment.sourceID.map { microphones.contains($0) } == true ? "Mic" : "Audio"
    }

    func savedName(for segment: TimedTranscriptSegment) -> String? {
        let reference = reference(for: segment)
        if manualNames.contains(where: { $0.reference == reference }) || recognized.contains(where: { $0.reference == reference }) {
            return label(for: segment)
        }
        return nil
    }

    private func bestTurn(for segment: TimedTranscriptSegment) -> SpeakerTurn? {
        guard let range = segment.originalRange, let source = segment.sourceID, let entries = sources[source] else { return nil }
        var low = 0, high = entries.count
        while low < high {
            let mid = (low + high) / 2
            if entries[mid].turn.originalRange.start < range.end { low = mid + 1 } else { high = mid }
        }
        var index = low
        var best: Entry?
        var bestOverlap = 0.0
        while index > 0 {
            index -= 1
            let entry = entries[index]
            if entry.maxEnd <= range.start { break }
            let overlap = min(entry.turn.originalRange.end, range.end) - max(entry.turn.originalRange.start, range.start)
            if overlap > 0 && (overlap > bestOverlap || (overlap == bestOverlap && entry.order > (best?.order ?? -1))) {
                best = entry
                bestOverlap = overlap
            }
        }
        return best?.turn
    }

}

/// Labels are anonymous and valid only within one diarization revision. A nil
/// speaker is explicitly unknown; overlapping turns are intentionally legal.
nonisolated struct SpeakerTurn: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let sourceID: UUID
    let speakerID: UUID?
    let originalRange: AudioRange
}

/// Restricts a model turn to recorded intervals, excluding padded capture gaps.
nonisolated enum DiarizationTurnCoverage {
    static func intersections(_ turn: AudioRange, coverage: [AudioRange]) -> [AudioRange] {
        coverage.compactMap { recorded in
            let start = max(turn.start, recorded.start)
            let end = min(turn.end, recorded.end)
            return end > start ? AudioRange(start: start, end: end) : nil
        }
    }
}

nonisolated struct DiarizationProvenance: Codable, Equatable, Sendable {
    let modelID: String
    let modelVersion: String
    let runtimeVersion: String
}

nonisolated struct DiarizationRevision: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let sourceAudioRevisionID: UUID
    let originalRange: AudioRange?
    let provenance: DiarizationProvenance
    let turns: [SpeakerTurn]
}

nonisolated struct DiarizationJob: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let inputRevisionID: UUID
    let originalRange: AudioRange?
    let provenance: DiarizationProvenance
    var state: ProcessingState
    var failure: ProcessingFailure? = nil
    var selectionRevisionID: UUID? = nil
}

nonisolated struct DiarizationAudioChunk: Equatable, Sendable {
    let sourceID: UUID
    let relativePath: String
    let originalRange: AudioRange
}
nonisolated struct DiarizationRequest: Equatable, Sendable {
    let inputRevisionID: UUID
    let activeRange: AudioRange?
    let chunks: [DiarizationAudioChunk]
}
nonisolated struct DiarizationCapabilities: Equatable, Sendable {
    let supportsOverlap: Bool
    let availability: TranscriptionAvailability
}
nonisolated enum DiarizationError: Error, Equatable, Sendable {
    case unavailable, assetsMissing, invalidInput, invalidOutput, cancelled, failed
}
protocol FileDiarizing: Sendable {
    func capabilities() async -> DiarizationCapabilities
    func diarize(_ request: DiarizationRequest) async throws -> DiarizationRevision
}
protocol DiarizationStore: Sendable {
    func enqueueDiarization(meetingID: UUID, job: DiarizationJob) async throws
    func startDiarization(meetingID: UUID, jobID: UUID) async throws
    func cancelDiarization(meetingID: UUID, jobID: UUID) async throws
    func failDiarization(meetingID: UUID, jobID: UUID, failure: ProcessingFailure) async throws
    func completeDiarization(meetingID: UUID, jobID: UUID, revision: DiarizationRevision) async throws
}

protocol LiveSpeakerAnalyzing: Sendable {
    func available() async -> Bool
    func analyze(_ blocks: [RecordingAudioBlock]) async throws -> [SpeakerTurn]
    func close() async
}
extension LiveSpeakerAnalyzing {
    func close() async {}
}

/// Keeps the recording UI informed when no supported speaker model is listed.
struct UnavailableLiveSpeakerAnalyzer: LiveSpeakerAnalyzing {
    func available() async -> Bool { false }
    func analyze(_ blocks: [RecordingAudioBlock]) async throws -> [SpeakerTurn] { throw DiarizationError.unavailable }
}
