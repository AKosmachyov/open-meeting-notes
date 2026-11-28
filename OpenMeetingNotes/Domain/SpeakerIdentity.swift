import Foundation

/// Spaces with different model revisions or feature extraction backends must
/// never be compared, even when their vectors have the same dimension.
nonisolated struct SpeakerEmbeddingSpace: Codable, Equatable, Hashable, Sendable {
    let modelID: String
    let modelVersion: String
    let runtimeVersion: String
    let dimension: Int
}
nonisolated struct SpeakerEnrollment: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let seriesID: UUID
    let participantID: UUID
    let meetingID: UUID
    let diarizationRevisionID: UUID
    let correctionRevisionID: UUID
    let speakerID: UUID
    let sourceID: UUID
    let originalRange: AudioRange
    let space: SpeakerEmbeddingSpace
    /// Private local data. Never put in logs, exports, or network requests.
    let vector: [Float]
    let createdAt: Date
}
nonisolated struct SpeakerSuggestion: Equatable, Identifiable, Sendable {
    var id: UUID { participantID }
    let participantID: UUID
    let score: Float
    let enrollmentID: UUID
}
nonisolated enum SpeakerIdentityError: Error, Equatable { case invalidEmbedding, invalidEnrollment, unavailable, storage, staleInput, ambiguousPerson }
protocol SpeakerEmbeddingEngine: Sendable {
    var space: SpeakerEmbeddingSpace { get }
    func embed(samples: [Float], sampleRate: Int) async throws -> [Float]
}
protocol SpeakerEnrollmentStore: Sendable {
    func enroll(_ item: SpeakerEnrollment) async throws
    func enrollments(seriesID: UUID) async throws -> [SpeakerEnrollment]
    func removeEnrollment(id: UUID) async throws
    func removeParticipant(seriesID: UUID, participantID: UUID) async throws
    func removeMeeting(id: UUID) async throws
    func removeSeries(id: UUID) async throws
}
/// Persisted with a series change so private profile cleanup can be retried.
nonisolated struct SpeakerProfileCleanup: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let seriesID: UUID
    /// nil means the whole series was deleted.
    let participantID: UUID?
}
protocol SpeakerProfileCleanupStore: MeetingSeriesStore {
    func pendingSpeakerProfileCleanups() async throws -> [SpeakerProfileCleanup]
    func completeSpeakerProfileCleanup(id: UUID) async throws
}
nonisolated enum SpeakerIdentityMatching {
    static func validate(_ vector: [Float], space: SpeakerEmbeddingSpace) throws {
        guard !space.modelID.isEmpty, !space.modelVersion.isEmpty, !space.runtimeVersion.isEmpty,
              (1...4096).contains(space.dimension), vector.count == space.dimension,
              vector.allSatisfy(\.isFinite) else { throw SpeakerIdentityError.invalidEmbedding }
        let squared = vector.reduce(0.0) { $0 + Double($1) * Double($1) }
        guard squared.isFinite, squared > 0.99, squared < 1.01 else { throw SpeakerIdentityError.invalidEmbedding }
    }
    /// Scores are uncalibrated candidates only. Callers must never use this to
    /// name a speaker without a separate, explicit user confirmation.
    static func suggestions(vector: [Float], space: SpeakerEmbeddingSpace, seriesID: UUID,
                            excludingMeetingID: UUID, enrollments: [SpeakerEnrollment]) throws -> [SpeakerSuggestion] {
        try validate(vector, space: space)
        var best: [UUID: SpeakerSuggestion] = [:]
        for item in enrollments where item.seriesID == seriesID && item.meetingID != excludingMeetingID && item.space == space {
            try validate(item.vector, space: item.space)
            let score = zip(vector, item.vector).reduce(Float.zero) { $0 + $1.0 * $1.1 }
            guard score.isFinite else { throw SpeakerIdentityError.invalidEmbedding }
            if best[item.participantID] == nil || score > best[item.participantID]!.score {
                best[item.participantID] = .init(participantID: item.participantID, score: score, enrollmentID: item.id)
            }
        }
        return best.values.sorted { $0.score == $1.score ? $0.participantID.uuidString < $1.participantID.uuidString : $0.score > $1.score }
    }
}

/// A recording-local identity, independent of its display name.
nonisolated struct MeetingSpeakerReference: Codable, Hashable, Sendable {
    let sourceID: UUID?
    var diarizationID: UUID? = nil
    var speakerID: UUID? = nil
    var providerLabel: String? = nil
    var segmentID: UUID? = nil
}
nonisolated enum VoiceEnrollmentStatus: String, Codable, Sendable {
    case saved, learning, modelMissing, insufficientSpeech, forgotten, failed
    var message: String {
        switch self {
        case .saved: "Voice saved"
        case .learning: "Name saved—learning voice…"
        case .forgotten: "Name saved—voice forgotten"
        case .modelMissing: "Name saved—voice model not installed"
        case .insufficientSpeech: "Name saved—not enough clear speech"
        case .failed: "Name saved—voice could not be saved. Rename again to retry."
        }
    }
}
nonisolated struct SavedPerson: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var name: String
}
nonisolated struct SavedVoiceSample: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let personID: UUID
    let meetingID: UUID
    let reference: MeetingSpeakerReference
    let space: SpeakerEmbeddingSpace
    let vector: [Float]
}
nonisolated struct SavedPeopleLibrary: Codable, Equatable, Sendable {
    var version: UUID
    var people: [SavedPerson]
    var voices: [SavedVoiceSample]
    static let empty = SavedPeopleLibrary(version: UUID(uuidString: "00000000-0000-0000-0000-000000000000")!, people: [], voices: [])
}
nonisolated struct MeetingSpeakerName: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let audioRevisionID: UUID?
    let reference: MeetingSpeakerReference
    let personID: UUID
    var name: String
    var status: VoiceEnrollmentStatus
}
nonisolated struct SpeakerRenameRequest: Sendable {
    let reference: MeetingSpeakerReference
    let audioRevisionID: UUID?
    let transcriptRevisionID: UUID?
    let name: String
    var personID: UUID? = nil
    var createSeparatePerson = false
    var additionalReferences: [MeetingSpeakerReference] = []
    var references: [MeetingSpeakerReference] {
        ([reference] + additionalReferences).reduce(into: []) { result, reference in
            if !result.contains(reference) { result.append(reference) }
        }
    }
}
nonisolated struct SpeakerRecognitionKey: Codable, Equatable, Sendable {
    let audioID: UUID
    let selectionID: UUID?
    let diarizationID: UUID
    let correctionID: UUID?
    let transcriptID: UUID?
    let namingID: UUID?
    let libraryVersion: UUID
    let space: SpeakerEmbeddingSpace
    // Optional for snapshots written before matching-policy versioning.
    var matchingVersion: Int? = nil
    /// Notes can reuse labels tied to the saved transcript after playback is trimmed.
    func matchesDisplayInput(_ meeting: Meeting, requireCurrentSelection: Bool = true) -> Bool {
        guard audioID == meeting.audioRevisionID, let diarization = meeting.diarizationRevisions?.last,
              diarization.sourceAudioRevisionID == audioID, diarizationID == diarization.id,
              correctionID == meeting.speakerCorrections?.last(where: { $0.diarizationRevisionID == diarizationID })?.id,
              transcriptID == meeting.transcriptRevisions.last?.id else { return false }
        return !requireCurrentSelection || (selectionID == meeting.audioSelection?.id && diarization.originalRange == meeting.activeRange)
    }

    static func make(meeting: Meeting, library: SavedPeopleLibrary, space: SpeakerEmbeddingSpace) -> Self? {
        guard let audio = meeting.audioRevisionID, let diarization = meeting.diarizationRevisions?.last,
              diarization.sourceAudioRevisionID == audio, diarization.originalRange == meeting.activeRange else { return nil }
        return .init(audioID: audio, selectionID: meeting.audioSelection?.id, diarizationID: diarization.id,
                     correctionID: meeting.speakerCorrections?.last(where: { $0.diarizationRevisionID == diarization.id })?.id,
                     transcriptID: meeting.transcriptRevisions.last?.id, namingID: meeting.speakerNamingRevisionID,
                     libraryVersion: library.version, space: space, matchingVersion: 1)
    }
}
nonisolated struct RecognizedPerson: Codable, Equatable, Sendable {
    let reference: MeetingSpeakerReference
    let personID: UUID
    var name: String
}
nonisolated struct SpeakerRecognitionWork: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let key: SpeakerRecognitionKey
    var state: ProcessingState
    var assignments: [RecognizedPerson] = []
}
nonisolated enum SavedVoiceMatching {
    static func match(vector: [Float], space: SpeakerEmbeddingSpace, library: SavedPeopleLibrary) throws -> SavedPerson? {
        try SpeakerIdentityMatching.validate(vector, space: space)
        var scores: [UUID: Float] = [:]
        // Every saved sample comes from explicit teaching. It remains valid when
        // re-detection assigns new cluster IDs in the meeting that taught it.
        for sample in library.voices where sample.space == space {
            try SpeakerIdentityMatching.validate(sample.vector, space: space)
            let score = zip(vector, sample.vector).reduce(Float.zero) { $0 + $1.0 * $1.1 }
            scores[sample.personID] = max(scores[sample.personID] ?? -1, score)
        }
        let ranked = scores.sorted { $0.value == $1.value ? $0.key.uuidString < $1.key.uuidString : $0.value > $1.value }
        guard let first = ranked.first, first.value >= 0.60,
              ranked.count == 1 || first.value - ranked[1].value >= 0.10 else { return nil }
        return library.people.first { $0.id == first.key }
    }
}

/// Narrow UI access never exposes stored voice vectors.
@MainActor struct SavedPeopleActions {
    let list: () async throws -> [SavedPerson]
    let renameSpeaker: (UUID, SpeakerRenameRequest) async throws -> VoiceEnrollmentStatus
    let renamePerson: (UUID, String) async throws -> Void
    let forgetVoice: (UUID) async throws -> Void
}
