import Foundation

/// Known missing or corrupt recovery intervals cannot be represented as
/// complete processing input for the selected audio.
nonisolated enum ProcessingAudioAvailability {
    static func isComplete(_ meeting: Meeting) -> Bool {
        if let active = meeting.activeRange,
           (!active.start.isFinite || !active.end.isFinite || active.start < 0 || active.end <= active.start) { return false }
        return !(meeting.recordingRecovery?.unavailable ?? []).contains { item in
            let range = item.range
            guard range.start.isFinite, range.end.isFinite, range.start >= 0, range.end > range.start else { return true }
            guard let active = meeting.activeRange else { return true }
            return range.start < active.end && range.end > active.start
        }
    }
}

/// Audio coordinates are seconds on the immutable original-recording timeline.
/// A missing range means that the engine did not provide trustworthy timing.
nonisolated struct TimedTranscriptSegment: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let text: String
    let originalRange: AudioRange?
    let language: String?
    let sourceID: UUID?
    let isFinal: Bool
    // The range is approximate when a restart join split an engine segment.
    let isTimingUncertain: Bool?
    let unverifiedSpeakerLabel: String?

    init(id: UUID, text: String, originalRange: AudioRange?, language: String?, sourceID: UUID? = nil, isFinal: Bool = true, isTimingUncertain: Bool? = nil, unverifiedSpeakerLabel: String? = nil) {
        self.id = id
        self.text = text
        self.originalRange = originalRange
        self.language = language
        self.sourceID = sourceID
        self.isFinal = isFinal
        self.isTimingUncertain = isTimingUncertain
        self.unverifiedSpeakerLabel = unverifiedSpeakerLabel
    }
}

nonisolated struct TranscriptionOutput: Equatable, Sendable {
    let inputRevisionID: UUID
    let segments: [TimedTranscriptSegment]
}

nonisolated enum TranscriptionMode: String, Codable, Sendable { case live, file }
nonisolated enum TranscriptionAvailability: Equatable, Sendable {
    case available, permissionRequired, assetsMissing, unavailable
}
nonisolated enum LanguageSupport: Equatable, Sendable {
    case any, known(Set<String>), unknown
}
nonisolated enum LanguageRestriction: Equatable, Sendable {
    case enforced, hintOnly, unsupported
}
nonisolated enum CheckpointSupport: Equatable, Sendable {
    case none, restartWithOverlap, engineCheckpoint
}
nonisolated struct TranscriptionCapabilities: Equatable, Sendable {
    let modes: Set<TranscriptionMode>
    let supportsDiarization: Bool
    let languages: LanguageSupport
    let languageRestriction: LanguageRestriction
    /// nil means availability without a network is unknown.
    let worksOffline: Bool?
    let checkpoint: CheckpointSupport
    let availability: TranscriptionAvailability
}

nonisolated enum TranscriptionError: Error, Equatable, Sendable {
    case unsupportedMode, unsupportedLanguage, languageRestrictionUnsupported
    case permissionRequired, assetsMissing, unavailable, invalidInput
    case cancelled, interrupted, invalidOutput, failed
}

nonisolated struct TranscriptionOptions: Equatable, Sendable {
    let languageHints: Set<String>
    /// First language in the user's ordered preferences; hints remain available to multilingual engines.
    let primaryLanguage: String?

    init(languageHints: Set<String>, requireLanguageRestriction: Bool, primaryLanguage: String? = nil) {
        self.languageHints = languageHints
        self.requireLanguageRestriction = requireLanguageRestriction
        self.primaryLanguage = primaryLanguage
    }

    init(preferredLanguages: [String], requireLanguageRestriction: Bool = false) {
        self.init(languageHints: Set(preferredLanguages), requireLanguageRestriction: requireLanguageRestriction,
                  primaryLanguage: preferredLanguages.first)
    }

    func appleSpeechLanguage(systemLanguage: String) throws -> String {
        guard !requireLanguageRestriction || languageHints.isEmpty else { throw TranscriptionError.languageRestrictionUnsupported }
        if let primaryLanguage, languageHints.contains(primaryLanguage) { return primaryLanguage }
        guard languageHints.count <= 1 else { throw TranscriptionError.languageRestrictionUnsupported }
        return languageHints.first ?? systemLanguage
    }
    /// If true, hints must be enforced rather than merely suggested.
    let requireLanguageRestriction: Bool
}

/// Relative app-owned references are resolved by an infrastructure adapter.
nonisolated struct TranscriptionAudioChunk: Equatable, Sendable {
    let relativePath: String
    let sourceID: UUID
    let originalRange: AudioRange
}
nonisolated struct FileTranscriptionRequest: Equatable, Sendable {
    let inputRevisionID: UUID
    let chunks: [TranscriptionAudioChunk]
    let activeRange: AudioRange?
    let options: TranscriptionOptions
}
nonisolated struct LiveTranscriptionRequest: Equatable, Sendable {
    let inputRevisionID: UUID
    let options: TranscriptionOptions
}
nonisolated struct TranscriptionProgress: Equatable, Sendable {
    let fraction: Double?
    let processedOriginalTime: Double?
}

/// Engines must stop underlying work when the caller cancels its task. A
/// replacement transcript becomes durable only through the processing store.
protocol FileTranscribing: Sendable {
    func capabilities() async -> TranscriptionCapabilities
    func transcribe(_ request: FileTranscriptionRequest,
                    progress: @escaping @Sendable (TranscriptionProgress) async -> Void) async throws -> TranscriptionOutput
}

/// The session owns one live stream. Audio handoff is independent of durable
/// capture; dropped input is reported by the caller and must not block capture.
/// Engines that can stream stable, timed results while retaining their normal
/// file API. These callbacks are staged; they are never published directly.
protocol CheckpointingFileTranscribing: FileTranscribing {
    var checkpointEngineID: String { get }
    var checkpointEngineVersion: String { get }
    func transcribe(_ request: FileTranscriptionRequest,
                    progress: @escaping @Sendable (TranscriptionProgress) async -> Void,
                    finalized: @escaping @Sendable (TimedTranscriptSegment) async -> Void) async throws -> TranscriptionOutput
}
protocol LiveTranscribing: Sendable {
    func capabilities() async -> TranscriptionCapabilities
    func start(_ request: LiveTranscriptionRequest) async throws -> any LiveTranscriptionSession
}
protocol LiveTranscriptionSession: Sendable {
    nonisolated var results: AsyncThrowingStream<TimedTranscriptSegment, any Error> { get }
    func append(_ block: RecordingAudioBlock) async throws
    func finish() async throws
    func cancel() async
}
