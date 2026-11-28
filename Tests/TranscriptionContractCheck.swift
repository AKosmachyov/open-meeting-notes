import Foundation

actor TestTranscriber: FileTranscribing {
    let advertised: TranscriptionCapabilities
    let delay: Bool
    init(_ advertised: TranscriptionCapabilities, delay: Bool = false) { self.advertised = advertised; self.delay = delay }
    func capabilities() -> TranscriptionCapabilities { advertised }
    func transcribe(_ request: FileTranscriptionRequest, progress: @escaping @Sendable (TranscriptionProgress) async -> Void) async throws -> TranscriptionOutput {
        _ = try TranscriptionCapabilityCheck.evaluate(advertised, mode: .file, options: request.options)
        if delay {
            do { try await Task.sleep(for: .seconds(30)) } catch { throw TranscriptionError.cancelled }
        }
        try Task.checkCancellation()
        await progress(TranscriptionProgress(fraction: 1, processedOriginalTime: nil))
        return TranscriptionOutput(inputRevisionID: request.inputRevisionID, segments: [TimedTranscriptSegment(id: UUID(), text: "fixture", originalRange: nil, language: "en")])
    }
}

actor TestLiveSession: LiveTranscriptionSession {
    nonisolated let results: AsyncThrowingStream<TimedTranscriptSegment, any Error>
    private let continuation: AsyncThrowingStream<TimedTranscriptSegment, any Error>.Continuation
    private var ended = false
    init() {
        let pair = AsyncThrowingStream<TimedTranscriptSegment, any Error>.makeStream()
        results = pair.stream
        continuation = pair.continuation
    }
    func append(_ block: RecordingAudioBlock) throws {
        guard !ended, block.isValid else { throw TranscriptionError.invalidInput }
        continuation.yield(TimedTranscriptSegment(id: UUID(), text: "live fixture", originalRange: AudioRange(start: block.start, end: block.end), language: nil))
    }
    func finish() { ended = true; continuation.finish() }
    func cancel() { ended = true; continuation.finish(throwing: TranscriptionError.cancelled) }
}

actor TestLiveTranscriber: LiveTranscribing {
    let advertised: TranscriptionCapabilities
    init(_ capabilities: TranscriptionCapabilities) { advertised = capabilities }
    func capabilities() -> TranscriptionCapabilities { advertised }
    func start(_ request: LiveTranscriptionRequest) throws -> any LiveTranscriptionSession {
        _ = try TranscriptionCapabilityCheck.evaluate(advertised, mode: .live, options: request.options)
        return TestLiveSession()
    }
}

/// Reusable checks apply to any file adapter that can run the same fixture.
struct FileTranscriptionContractFixture {
    static func checkMissingTimestamp(_ adapter: any FileTranscribing, request: FileTranscriptionRequest) async throws {
        let output = try await adapter.transcribe(request) { _ in }
        precondition(output.inputRevisionID == request.inputRevisionID)
        precondition(output.segments.count == 1 && output.segments[0].originalRange == nil)
    }
}

@main struct TranscriptionContractCheck {
    static func main() async throws {
        precondition(TranscriptionFeedback(.unsupportedLanguage) == .unsupportedLanguage)
        precondition(TranscriptionFeedback(.assetsMissing) == .assetsMissing)
        precondition(TranscriptionFeedback(.languageRestrictionUnsupported) == .restrictionUnavailable)
        let capabilities = TranscriptionCapabilities(modes: [.file], supportsDiarization: false,
            languages: .known(["en", "ru"]), languageRestriction: .hintOnly,
            worksOffline: nil, checkpoint: .restartWithOverlap, availability: .available)
        let options = TranscriptionOptions(languageHints: ["en"], requireLanguageRestriction: false)
        let result = try TranscriptionCapabilityCheck.evaluate(capabilities, mode: .file, options: options)
        precondition(result.warnings == [.languageHintsNotEnforced, .offlineUnknown])
        let multilingual: Set<String> = ["en-US", "ru-RU"]
        try TranscriptionCapabilityCheck.validateLocalHints(multilingual, supported: ["en-US", "ru-RU"])
        try TranscriptionCapabilityCheck.validateLocalHints(["en", "ru"], supported: ["en-US", "en-GB", "ru-RU"])
        try TranscriptionCapabilityCheck.validateLocalHints(["EN", "ru_RU"], supported: ["en-US", "ru"])
        try TranscriptionCapabilityCheck.validateLocalHints(["es-MX", "en-US"], supported: ["es", "en"])
        do { try TranscriptionCapabilityCheck.validateLocalHints(["en-GB"], supported: ["en-US"]); fatalError("different region accepted") } catch TranscriptionError.unsupportedLanguage {}
        precondition(TranscriptionCapabilityCheck.localRuntimeLanguage(["haw-US"], automaticallyDetects: false) == "haw")
        precondition(TranscriptionCapabilityCheck.localRuntimeLanguage(multilingual, automaticallyDetects: false) == nil)
        precondition(TranscriptionCapabilityCheck.localRuntimeLanguage(["ru-RU"], automaticallyDetects: false) == "ru")
        precondition(TranscriptionCapabilityCheck.localRuntimeLanguage(["ru-RU"], automaticallyDetects: true) == nil)
        do { try TranscriptionCapabilityCheck.validateLocalHints(multilingual, supported: ["ru-RU"]); fatalError("unsupported hint accepted") } catch TranscriptionError.unsupportedLanguage {}
        let local = TranscriptionCapabilities(modes: [.file, .live], supportsDiarization: false, languages: .known(multilingual), languageRestriction: .unsupported, worksOffline: true, checkpoint: .none, availability: .available)
        let warnings = try TranscriptionCapabilityCheck.evaluate(local, mode: .live, options: .init(languageHints: multilingual, requireLanguageRestriction: false)).warnings
        precondition(warnings == [.languageHintsNotEnforced])
        let broadWarnings = try TranscriptionCapabilityCheck.evaluate(local, mode: .file, options: .init(languageHints: ["en", "ru"], requireLanguageRestriction: false)).warnings
        precondition(broadWarnings == [.languageHintsNotEnforced])
        do { _ = try TranscriptionCapabilityCheck.evaluate(capabilities, mode: .live, options: options); fatalError("unsupported mode accepted") } catch TranscriptionError.unsupportedMode {}
        do { _ = try TranscriptionCapabilityCheck.evaluate(capabilities, mode: .file, options: TranscriptionOptions(languageHints: ["fr"], requireLanguageRestriction: false)); fatalError("unsupported language accepted") } catch TranscriptionError.unsupportedLanguage {}
        do { _ = try TranscriptionCapabilityCheck.evaluate(capabilities, mode: .file, options: TranscriptionOptions(languageHints: ["en"], requireLanguageRestriction: true)); fatalError("unenforced restriction accepted") } catch TranscriptionError.languageRestrictionUnsupported {}
        let missingAssets = TranscriptionCapabilities(modes: [.file], supportsDiarization: false, languages: .any, languageRestriction: .unsupported, worksOffline: true, checkpoint: .none, availability: .assetsMissing)
        do { _ = try TranscriptionCapabilityCheck.evaluate(missingAssets, mode: .file, options: options); fatalError("missing assets accepted") } catch TranscriptionError.assetsMissing {}
        let request = FileTranscriptionRequest(inputRevisionID: UUID(), chunks: [], activeRange: nil, options: options)
        try await FileTranscriptionContractFixture.checkMissingTimestamp(TestTranscriber(capabilities), request: request)
        let delayed = TestTranscriber(capabilities, delay: true)
        let task = Task { try await delayed.transcribe(request) { _ in } }
        task.cancel()
        do { _ = try await task.value; fatalError("cancellation ignored") } catch TranscriptionError.cancelled {}
        let liveCapabilities = TranscriptionCapabilities(modes: [.live], supportsDiarization: false, languages: .any, languageRestriction: .enforced, worksOffline: true, checkpoint: .none, availability: .available)
        let live = TestLiveTranscriber(liveCapabilities)
        let session = try await live.start(LiveTranscriptionRequest(inputRevisionID: request.inputRevisionID, options: options))
        let block = RecordingAudioBlock(sourceID: UUID(), start: 2, sampleRate: 8000, channels: 1, samples: Data(repeating: 0, count: 32))
        try await session.append(block)
        try await session.finish()
        var segments: [TimedTranscriptSegment] = []
        for try await segment in session.results { segments.append(segment) }
        precondition(segments.count == 1 && segments[0].originalRange?.start == 2 && segments[0].originalRange?.end == block.end)
        let cancelledSession = try await live.start(LiveTranscriptionRequest(inputRevisionID: request.inputRevisionID, options: options))
        await cancelledSession.cancel()
        do { for try await _ in cancelledSession.results {}; fatalError("live cancellation not reported") } catch TranscriptionError.cancelled {}
        print("Transcription contract checks passed")
    }
}
