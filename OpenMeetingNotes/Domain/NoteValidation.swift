import Foundation

nonisolated struct NoteGenerationJob: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let transcriptRevisionID: UUID
    let providerID: UUID
    let providerName: String
    let model: String
    let destination: URL
    var state: ProcessingState
    var speakerStateID: UUID? = nil
    var template: NotePromptTemplate? = nil
    var costEstimate: NoteCostEstimate? = nil
}
nonisolated struct GeneratedNoteRevision: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let jobID: UUID
    let transcriptRevisionID: UUID
    let providerName: String
    let model: String
    let destination: URL
    let createdAt: Date
    let draft: NoteDraft
    var parentRevisionID: UUID? = nil
    var userEdited: Bool? = nil
    var speakerStateID: UUID? = nil
    var template: NotePromptTemplate? = nil
}
nonisolated enum NoteEdit: Sendable, Equatable {
    case replaceDraft(NoteDraft)
    case setActionCompleted(index: Int, completed: Bool)
}
nonisolated enum NoteEditingError: Error, Equatable { case staleRevision, invalidEdit }
protocol NoteGenerationStore: Sendable {
    func enqueueNote(meetingID: UUID, job: NoteGenerationJob) async throws
    func startNote(meetingID: UUID, jobID: UUID) async throws
    func cancelNote(meetingID: UUID, jobID: UUID) async throws
    func failNote(meetingID: UUID, jobID: UUID) async throws
    func completeNote(meetingID: UUID, jobID: UUID, draft: NoteDraft) async throws
}
nonisolated enum NoteValidation {
    static func currentTranscript(meeting: Meeting) -> TranscriptRevision? {
        guard let revision = meeting.transcriptRevisions.last,
              !revision.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return revision
    }

    static func speakerStateID(meeting: Meeting) -> UUID? {
        if let work = meeting.speakerRecognitionSnapshot ?? meeting.speakerRecognition,
           work.state == .completed, work.key.matchesDisplayInput(meeting, requireCurrentSelection: false),
           work.key.namingID == meeting.speakerNamingRevisionID { return work.id }
        if let id = meeting.speakerNamingRevisionID { return id }
        guard let diarization = meeting.diarizationRevisions?.last else { return nil }
        return meeting.speakerCorrections?.last(where: { $0.diarizationRevisionID == diarization.id })?.id ?? diarization.id
    }
    static func request(meeting: Meeting) throws -> NoteGenerationRequest {
        guard let revision = currentTranscript(meeting: meeting) else { throw NoteGenerationError.transcriptNeedsUpdate }
        let speakers = TranscriptSpeakerIndex(meeting: meeting, requireCurrentSelection: false)
        let segments: [NoteEvidenceInput]
        if let values = revision.segments, !values.isEmpty {
            segments = values.map { segment in
                .init(segmentID: segment.id, text: segment.text,
                      originalRange: segment.isTimingUncertain == true ? nil : segment.originalRange,
                      speaker: speakers.label(for: segment))
            }
        } else { segments = [.init(segmentID: revision.id, text: revision.text, originalRange: nil)] }
        guard Set(segments.map(\.segmentID)).count == segments.count else { throw NoteGenerationError.invalidInput }
        return .init(transcriptRevisionID: revision.id, transcriptText: revision.text, segments: segments)
    }
    private static func textOK(_ value: String, maximum: Int) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf8.count <= maximum &&
            !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.subtracting(.newlines).contains($0) })
    }
    static func actionValueIsQuoted(_ value: String, in evidence: [NoteEvidenceReference]) -> Bool {
        textOK(value, maximum: 200) && evidence.contains { $0.quote.localizedCaseInsensitiveContains(value) }
    }
    static func validate(_ draft: NoteDraft, request: NoteGenerationRequest) throws {
        guard draft.summary.count <= 500, draft.decisions.count <= 500, draft.actions.count <= 500,
              !draft.summary.isEmpty || !draft.decisions.isEmpty || !draft.actions.isEmpty else { throw NoteGenerationError.invalidResponse }
        guard Set(request.segments.map(\.segmentID)).count == request.segments.count else { throw NoteGenerationError.invalidInput }
        let segments = Dictionary(uniqueKeysWithValues: request.segments.map { ($0.segmentID, $0) })
        func evidenceOK(_ evidence: [NoteEvidenceReference]) -> Bool {
            !evidence.isEmpty && evidence.count <= 50 && evidence.allSatisfy { item in
                guard textOK(item.quote, maximum: 4000), let segment = segments[item.segmentID] else { return false }
                return segment.text.contains(item.quote)
            }
        }
        for item in draft.summary + draft.decisions {
            guard textOK(item.text, maximum: 10_000), evidenceOK(item.evidence) else { throw NoteGenerationError.invalidResponse }
        }
        for action in draft.actions {
            guard textOK(action.text, maximum: 10_000), evidenceOK(action.evidence) else { throw NoteGenerationError.invalidResponse }
            for value in [action.owner, action.dueDate].compactMap({ $0 }) {
                guard actionValueIsQuoted(value, in: action.evidence) else { throw NoteGenerationError.invalidResponse }
            }
        }
    }
}
