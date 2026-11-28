import Foundation

struct Meeting: Identifiable, Equatable, Codable, Sendable {
    let id: UUID
    var title: String
    let createdAt: Date
    var audio: [AudioSource] = []
    var audioRevisionID: UUID?
    // Optional for compatibility with records written before recording gaps existed.
    var audioGaps: [AudioGap]? = nil
    // Optional for compatibility with meetings saved before session controls.
    var recordingSession: RecordingSessionMetadata? = nil
    // Present only after an interrupted session has been inspected.
    var recordingRecovery: RecordingRecoveryMetadata? = nil
    // Write-ahead metadata for files being finalized; optional for older data.
    var pendingRecordingChunks: [PendingRecordingChunk]? = nil
    // Hidden from history while app-owned data is being removed.
    var deletionPending: Bool? = nil
    var activeRange: AudioRange?
    var audioSelection: AudioSelectionRevision? = nil
    var transcriptRevisions: [TranscriptRevision] = []
    var jobs: [ProcessingJob] = []
    // Optional for compatibility with meetings saved before speaker analysis.
    var diarizationRevisions: [DiarizationRevision]? = nil
    var diarizationJobs: [DiarizationJob]? = nil
    var speakerCorrections: [SpeakerCorrectionRevision]? = nil
    var postCallSpeakerDetection: Bool? = nil
    var speakerNames: [MeetingSpeakerName]? = nil
    var speakerNamingRevisionID: UUID? = nil
    var speakerRecognition: SpeakerRecognitionWork? = nil
    var speakerRecognitionSnapshot: SpeakerRecognitionWork? = nil
    var seriesID: UUID?
    var participants: [Participant] = []
    var notes: [GeneratedNotes] = []
    var generatedNoteRevisions: [GeneratedNoteRevision]? = nil
    var noteGenerationJobs: [NoteGenerationJob]? = nil
    // nil inherits app defaults; an empty override uses the system language.
    var preferredLanguages: [String]? = nil
}

nonisolated enum RecoveryChunkAvailability: String, Codable, Equatable, Sendable {
    case readable, missing, corrupt
}

nonisolated struct RecoveryUnavailableChunk: Codable, Equatable, Sendable {
    let sourceID: UUID
    let chunkID: UUID
    let range: AudioRange
    let reason: RecoveryChunkAvailability
}

nonisolated struct PendingRecordingChunk: Codable, Equatable, Sendable {
    let sourceID: UUID
    let sourceKind: String
    let chunk: AudioChunk
    let gaps: [AudioGap]
}

nonisolated struct RecordingRecoveryMetadata: Codable, Equatable, Sendable {
    let readableChunkIDs: [UUID]
    let unavailable: [RecoveryUnavailableChunk]
    let durableEnd: Double
}

nonisolated enum PersistedRecordingState: String, Codable, Sendable { case recording, paused, finished, failed }

nonisolated struct RecordingSessionMetadata: Codable, Equatable, Sendable {
    let state: PersistedRecordingState
    let activeDuration: Double
}

protocol RecordingSessionStore: Sendable {
    func updateRecordingSession(meetingID: UUID, revisionID: UUID,
                                state: PersistedRecordingState, activeDuration: Double) async throws
}

enum RecordingSessionStoreError: Error, Equatable { case invalidTransition, invalidDuration }

// All time coordinates are seconds from the beginning of the original recording.
nonisolated struct AudioRange: Codable, Equatable, Sendable {
    var start: Double
    var end: Double
}

nonisolated struct AudioSource: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var kind: String
    var chunks: [AudioChunk]
}

nonisolated struct AudioChunk: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    // Relative to the application's audio directory; never an external URL.
    var relativePath: String
    var originalRange: AudioRange
}

struct TranscriptRevision: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var sourceAudioRevisionID: UUID?
    var originalRange: AudioRange?
    var text: String
    // Older revisions may not have timed segments; nil never implies zero time.
    var segments: [TimedTranscriptSegment]? = nil
    // Missing on older revisions; these are treated as transcribed versions.
    var origin: TranscriptRevisionOrigin? = nil
    var parentRevisionID: UUID? = nil
    var createdAt: Date? = nil
    var provenance: TranscriptionProvenance? = nil
}

nonisolated struct TranscriptionProvenance: Codable, Equatable, Sendable {
    let provider: String
    let model: String
    let destination: URL?
}

enum TranscriptRevisionOrigin: String, Codable, Equatable, Sendable { case manual, imported }

struct TranscriptSegmentEdit: Equatable, Sendable {
    let segmentID: UUID
    let text: String
    var speakerLabel: String? = nil
    var updatesSpeakerLabel = false
}
enum TranscriptEdit: Equatable, Sendable {
    case wholeText(String)
    case segments([TranscriptSegmentEdit])
}
protocol TranscriptEditingStore: Sendable {
    func editTranscript(meetingID: UUID, expectedRevisionID: UUID, edit: TranscriptEdit) async throws -> UUID
}
enum TranscriptEditingError: Error, Equatable { case transcriptNotFound, staleRevision, invalidEdit }

enum ProcessingState: String, Codable, Sendable {
    case queued, running, failed, cancelled, completed
}

enum ProcessingFailure: String, Codable, Sendable {
    case unavailable, invalidInput, interrupted, storage, resumeConflict, unknown
}

struct ProcessingJob: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var state: ProcessingState
    var inputRevisionID: UUID?
    var checkpoint: Double?
    var progress: Double? = nil
    var failure: ProcessingFailure? = nil
    // Optional for compatibility with jobs created before resumable processing.
    var resumeCheckpoint: StoredTranscriptionCheckpoint? = nil
    var selectionRevisionID: UUID? = nil
    // Display name of the model chosen when this local job was started.
    var modelName: String? = nil
}

/// Private, staged processing state. It is never an active transcript.
struct StoredTranscriptionCheckpoint: Codable, Equatable, Sendable {
    let audioRevisionID: UUID
    let transcriptRevisionID: UUID?
    let activeRange: AudioRange?
    let engineID: String
    let engineVersion: String
    /// Ordered preferences: changing the primary language requires a fresh transcription.
    let languageIdentifiers: [String]
    let requireLanguageRestriction: Bool
    let positions: [TranscriptionSourcePosition]
    let finalizedSegments: [TimedTranscriptSegment]
}

struct TranscriptionSourcePosition: Codable, Equatable, Sendable {
    let sourceID: UUID
    let originalTime: Double
}

protocol TranscriptionCheckpointStore: Sendable {
    func saveTranscriptionCheckpoint(meetingID: UUID, jobID: UUID, checkpoint: StoredTranscriptionCheckpoint) async throws
    func resumeTranscription(meetingID: UUID, jobID: UUID, newJobID: UUID, expected: StoredTranscriptionCheckpoint) async throws
}

/// All mutations and result replacement must be committed in a single store transaction.
protocol ProcessingStore: Sendable {
    func enqueue(meetingID: UUID, job: ProcessingJob) async throws
    func start(meetingID: UUID, jobID: UUID) async throws
    func checkpoint(meetingID: UUID, jobID: UUID, progress: Double, checkpoint: Double?) async throws
    func cancel(meetingID: UUID, jobID: UUID) async throws
    func fail(meetingID: UUID, jobID: UUID, failure: ProcessingFailure) async throws
    func completeTranscript(meetingID: UUID, jobID: UUID, revision: TranscriptRevision) async throws
    func retry(meetingID: UUID, jobID: UUID, newJobID: UUID) async throws
}

enum ProcessingError: Error, Equatable {
    case meetingNotFound, jobNotFound, invalidTransition, staleInput, invalidProgress
}

struct MeetingSeries: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var title: String
    var participants: [Participant]
    var recurrence: SeriesRecurrence? = nil
    var preferredLanguages: [String]? = nil
    var liveTranscriptionEnabled: Bool? = nil
}

struct Participant: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var name: String
}

struct GeneratedNotes: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var transcriptRevisionID: UUID
    var text: String
    // Retained for reference when its input changes; older records decode as nil.
    var isStale: Bool? = nil
}

protocol MeetingRepository {
    func list() async throws -> [Meeting]
    func changes() async -> AsyncStream<Void>
}

extension MeetingRepository {
    func changes() async -> AsyncStream<Void> { AsyncStream { _ in } }
}

protocol MeetingEditingStore: Sendable {
    func renameMeeting(id: UUID, title: String) async throws
}

enum MeetingEditingError: Error, Equatable { case invalidTitle }
enum MeetingDeletionError: Error, Equatable { case activeRecording, sharedAudio }

protocol MeetingDeletionStore: Sendable {
    func beginDeletion(meetingID: UUID) async throws -> [UUID]
    func pendingDeletions() async throws -> [Meeting]
    func completeDeletion(meetingID: UUID) async throws
}
