import AVFoundation
import CoreMedia
import Foundation
import Speech

/// Each source is analyzed independently so overlapping voices do not overwrite
/// or collapse either input. Results retain the original source and time range.
actor AppleSpeechFileTranscriber: CheckpointingFileTranscribing {
    nonisolated let checkpointEngineID = "apple-speech-file"
    nonisolated var checkpointEngineVersion: String {
        ProcessInfo.processInfo.operatingSystemVersionString
    }
    private let repository: LocalMeetingRepository
    private let assets = AppleSpeechAssets()

    init(repository: LocalMeetingRepository) { self.repository = repository }

    func capabilities() async -> TranscriptionCapabilities {
        let available = SpeechTranscriber.isAvailable
        return TranscriptionCapabilities(
            modes: [.file],
            supportsDiarization: false,
            languages: .known(await assets.supportedLanguageIdentifiers()),
            languageRestriction: .hintOnly,
            worksOffline: true,
            checkpoint: .restartWithOverlap,
            availability: available ? .available : .unavailable
        )
    }

    func transcribe(
        _ request: FileTranscriptionRequest,
        progress: @escaping @Sendable (TranscriptionProgress) async -> Void
    ) async throws -> TranscriptionOutput {
        try await transcribe(request, progress: progress, finalized: { _ in })
    }

    func transcribe(
        _ request: FileTranscriptionRequest,
        progress: @escaping @Sendable (TranscriptionProgress) async -> Void,
        finalized: @escaping @Sendable (TimedTranscriptSegment) async -> Void
    ) async throws -> TranscriptionOutput {
        do {
            try Task.checkCancellation()
            // Apple Speech uses the first ordered preference; multilingual hints remain
            // available to other engines, without claiming language enforcement.
            let desired = try request.options.appleSpeechLanguage(
                systemLanguage: Locale.current.identifier
            )
            let localeID: String
            switch await assets.inspect(localeIdentifier: desired) {
            case .ready(let id): localeID = id
            case .assetsMissing: throw TranscriptionError.assetsMissing
            case .unsupportedLanguage:
                throw TranscriptionError.unsupportedLanguage
            case .unavailable: throw TranscriptionError.unavailable
            }
            guard !request.chunks.isEmpty else {
                throw TranscriptionError.invalidInput
            }
            var groups: [UUID: [AppleSpeechInputSequence.Chunk]] = [:]
            for chunk in request.chunks {
                try Task.checkCancellation()
                let range = chunk.originalRange
                guard range.start.isFinite, range.end.isFinite,
                    range.start >= 0, range.end > range.start
                else { throw TranscriptionError.invalidInput }
                let clipped: AudioRange
                if let active = request.activeRange {
                    guard active.start.isFinite, active.end.isFinite,
                        active.start >= 0, active.end >= active.start
                    else { throw TranscriptionError.invalidInput }
                    let start = max(range.start, active.start)
                    let end = min(range.end, active.end)
                    if end <= start { continue }
                    clipped = AudioRange(start: start, end: end)
                } else {
                    clipped = range
                }
                guard
                    let url = try await repository.audioURL(
                        for: chunk.relativePath
                    )
                else { throw TranscriptionError.invalidInput }
                groups[chunk.sourceID, default: []].append(
                    .init(url: url, originalRange: range, clippedRange: clipped)
                )
            }
            guard !groups.isEmpty else { throw TranscriptionError.invalidInput }
            let vocabulary = TranscriptionVocabulary.load()
            var segments: [TimedTranscriptSegment] = []
            let orderedIDs = groups.keys.sorted {
                $0.uuidString < $1.uuidString
            }
            for (index, id) in orderedIDs.enumerated() {
                try Task.checkCancellation()
                let chunks = groups[id]!.sorted {
                    $0.clippedRange.start < $1.clippedRange.start
                }
                segments += try await analyze(
                    chunks: chunks,
                    sourceID: id,
                    localeID: localeID,
                    vocabulary: vocabulary,
                    finalized: finalized
                )
                await progress(
                    TranscriptionProgress(
                        fraction: Double(index + 1) / Double(orderedIDs.count),
                        processedOriginalTime: nil
                    )
                )
            }
            segments.sort {
                ($0.originalRange?.start ?? .infinity)
                    < ($1.originalRange?.start ?? .infinity)
            }
            return TranscriptionOutput(
                inputRevisionID: request.inputRevisionID,
                segments: segments
            )
        } catch is CancellationError {
            throw TranscriptionError.cancelled
        } catch let error as TranscriptionError {
            throw error
        } catch is AppleSpeechInputSequence.Reader.InputError {
            throw TranscriptionError.invalidInput
        } catch { throw TranscriptionError.failed }
    }

    private func analyze(
        chunks: [AppleSpeechInputSequence.Chunk],
        sourceID: UUID,
        localeID: String,
        vocabulary: [String],
        finalized: @escaping @Sendable (TimedTranscriptSegment) async -> Void
    ) async throws -> [TimedTranscriptSegment] {
        let transcriber = SpeechTranscriber(
            locale: Locale(identifier: localeID),
            preset: .timeIndexedTranscriptionWithAlternatives
        )
        // Asset status is configuration-specific: recheck the actual preset.
        guard
            await AssetInventory.status(forModules: [transcriber]) == .installed
        else { throw TranscriptionError.assetsMissing }
        guard
            let format = await SpeechAnalyzer.bestAvailableAudioFormat(
                compatibleWith: [transcriber])
        else { throw TranscriptionError.unavailable }
        let reader = try AppleSpeechInputSequence.Reader(
            chunks: chunks,
            format: format
        )
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        if !vocabulary.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings = [.general: vocabulary]
            try await analyzer.setContext(context)
        }
        let results = Task { () throws -> [TimedTranscriptSegment] in
            var output: [TimedTranscriptSegment] = []
            for try await result in transcriber.results where result.isFinal {
                let start = result.range.start.seconds
                let end = result.range.end.seconds
                let range: AudioRange? =
                    start.isFinite && end.isFinite && start >= 0 && end >= start
                    ? AudioRange(start: start, end: end) : nil
                let segment = TimedTranscriptSegment(
                    id: UUID(),
                    text: String(result.text.characters),
                    originalRange: range,
                    language: localeID,
                    sourceID: sourceID
                )
                output.append(segment)
                await finalized(segment)
            }
            return output
        }
        return try await withTaskCancellationHandler {
            do {
                _ = try await analyzer.analyzeSequence(
                    AppleSpeechInputSequence(reader: reader)
                )
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                try Task.checkCancellation()
                return try await results.value
            } catch {
                await analyzer.cancelAndFinishNow()
                results.cancel()
                throw error
            }
        } onCancel: {
            results.cancel()
            Task { await analyzer.cancelAndFinishNow() }
        }
    }
}
