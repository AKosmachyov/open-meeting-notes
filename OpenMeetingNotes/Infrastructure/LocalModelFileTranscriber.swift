import Foundation
import TranscribeCpp

/// Keeps all native runtime objects and model leases inside this adapter. Each
/// source is processed separately; source audio is never modified.
actor LocalModelFileTranscriber: FileTranscribing {
    private let descriptor: LocalModelDescriptor
    private let assets: ModelAssetService
    private let repository: LocalMeetingRepository

    init(descriptor: LocalModelDescriptor, assets: ModelAssetService, repository: LocalMeetingRepository) {
        self.descriptor = descriptor
        self.assets = assets
        self.repository = repository
    }

    func capabilities() async -> TranscriptionCapabilities {
        let inventory = try? await assets.inventory()
        let installed = inventory?.installed.contains { $0.modelID == descriptor.id && $0.version == descriptor.version && $0.sha256 == descriptor.artifact.sha256 } == true
        return TranscriptionCapabilities(modes: [.file], supportsDiarization: false,
            languages: .known(Set(descriptor.languages)), languageRestriction: descriptor.id == "nemotron-3.5-asr-q8" ? .unsupported : .hintOnly,
            worksOffline: descriptor.offlineAfterInstall, checkpoint: .none,
            availability: installed ? .available : .assetsMissing)
    }

    func transcribe(_ request: FileTranscriptionRequest,
                    progress: @escaping @Sendable (TranscriptionProgress) async -> Void) async throws -> TranscriptionOutput {
        guard !request.chunks.isEmpty, descriptor.modes.contains(.file) else { throw TranscriptionError.invalidInput }
        guard !request.options.requireLanguageRestriction || request.options.languageHints.isEmpty else { throw TranscriptionError.languageRestrictionUnsupported }
        try TranscriptionCapabilityCheck.validateLocalHints(request.options.languageHints, supported: descriptor.languages)
        let lease: ModelUseLease
        do { lease = try await assets.acquire(modelID: descriptor.id) }
        catch {
            if Task.isCancelled || error is CancellationError { throw TranscriptionError.cancelled }
            throw TranscriptionError.assetsMissing
        }
        guard lease.url.lastPathComponent == descriptor.artifact.sha256 else {
            await assets.release(lease)
            throw TranscriptionError.assetsMissing
        }
        do {
            let result = try await process(request, lease: lease, progress: progress)
            await assets.release(lease)
            return result
        } catch {
            await assets.release(lease)
            if Task.isCancelled || error is CancellationError { throw TranscriptionError.cancelled }
            if let error = error as? TranscriptionError { throw error }
            throw TranscriptionError.failed
        }
    }

    private func process(_ request: FileTranscriptionRequest, lease: ModelUseLease,
                         progress: @escaping @Sendable (TranscriptionProgress) async -> Void) async throws -> TranscriptionOutput {
        try Task.checkCancellation()
        let model = try await Task.detached(priority: .userInitiated) { try Model(path: lease.url.path) }.value
        try Task.checkCancellation()
        let session = try model.session()
        let terms = TranscriptionVocabulary.load()
        let whisperPrompt = descriptor.id.hasPrefix("whisper-") && model.supports(.initialPrompt) && !terms.isEmpty
            ? terms.joined(separator: ", ") : nil
        let ordered = request.chunks.sorted {
            $0.sourceID == $1.sourceID ? $0.originalRange.start < $1.originalRange.start : $0.sourceID.uuidString < $1.sourceID.uuidString
        }
        var windowSource: UUID?
        var windowStart = 0.0
        var previousEnd = 0.0
        var samples: [Float] = []
        // Retain only lightweight metadata for the input pieces.
        var pieces: [(UUID, URL, AudioRange, AudioRange)] = []
        for chunk in ordered {
            let range = chunk.originalRange
            guard range.start.isFinite, range.end.isFinite, range.start >= 0, range.end > range.start else { throw TranscriptionError.invalidInput }
            let active = request.activeRange ?? range
            guard active.start.isFinite, active.end.isFinite, active.start >= 0, active.end >= active.start else { throw TranscriptionError.invalidInput }
            let start = max(range.start, active.start), end = min(range.end, active.end)
            guard end > start else { continue }
            guard let url = try await repository.audioURL(for: chunk.relativePath) else { throw TranscriptionError.invalidInput }
            if let last = pieces.last, last.0 == chunk.sourceID, start < last.3.end - 0.000_125 { throw TranscriptionError.invalidInput }
            var cursor = start
            while cursor < end {
                let next = min(end, cursor + 25)
                pieces.append((chunk.sourceID, url, range, AudioRange(start: cursor, end: next)))
                cursor = next
            }
        }
        guard !pieces.isEmpty else { throw TranscriptionError.invalidInput }
        // Windows overlap by two seconds so a word at a boundary retains its
        // surrounding context. Gaps and source changes never share a window.
        var output: [TimedTranscriptSegment] = []
        var completed = 0
        var previousWindowText: String?
        var hasNewAudio = false
        let maximumFrames = 25 * 16_000
        let overlapFrames = 2 * 16_000
        func runWindow(retainOverlap: Bool) async throws {
            guard let source = windowSource, !samples.isEmpty, hasNewAudio else {
                if !retainOverlap { samples = []; windowSource = nil; previousWindowText = nil }
                return
            }
            let start = windowStart, duration = Double(samples.count) / 16_000
            let audio = samples
            let language = TranscriptionCapabilityCheck.localRuntimeLanguage(request.options.languageHints, automaticallyDetects: descriptor.id == "nemotron-3.5-asr-q8")
            let transcript = try await session.run(audio, options: RunOptions(timestamps: .auto, language: language, family: whisperPrompt.map { .whisper(WhisperRunOptions(initialPrompt: $0)) }))
            try Task.checkCancellation()
            let raw = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let overlapWords = transcript.words.map {
                LocalModelTranscriptMerger.TimedWord(text: $0.text, start: Double($0.t0Ms) / 1000, end: Double($0.t1Ms) / 1000)
            }
            let limit = LocalModelTranscriptMerger.overlapPrefixWordLimit(overlapWords, raw: raw, overlap: Double(overlapFrames) / 16_000)
            let text = previousWindowText.map { LocalModelTranscriptMerger.trimRepeatedPrefix(raw, after: $0, maxConsumedWords: limit) } ?? raw
            if !text.isEmpty {
                let enginePieces = transcript.segments.map {
                    LocalModelTranscriptMerger.TimedPiece(text: $0.text, start: Double($0.t0Ms) / 1000, end: Double($0.t1Ms) / 1000)
                }
                let pieces = LocalModelTranscriptMerger.sentencePieces(overlapWords, raw: raw, duration: duration) ?? enginePieces
                if transcript.timestampKind != .none,
                   let timed = LocalModelTranscriptMerger.retainedPieces(pieces, raw: raw, retained: text, duration: duration) {
                    output.append(contentsOf: timed.map { retained in
                        let piece = retained.piece
                        return TimedTranscriptSegment(id: UUID(), text: piece.text.trimmingCharacters(in: .whitespacesAndNewlines),
                            originalRange: AudioRange(start: start + piece.start, end: start + min(piece.end, duration)),
                            language: transcript.language, sourceID: source, isTimingUncertain: retained.uncertain ? true : nil)
                    })
                } else {
                    var originalRange: AudioRange?
                    if text == raw, transcript.timestampKind != .none, !transcript.segments.isEmpty {
                        let begin = Double(transcript.segments.map(\.t0Ms).min()!) / 1000
                        let end = Double(transcript.segments.map(\.t1Ms).max()!) / 1000
                        if begin >= 0, begin < duration, end > begin, end <= duration + 0.25 {
                            originalRange = AudioRange(start: start + begin, end: start + min(end, duration))
                        }
                    }
                    // A whole-window result is an approximate seek point even when
                    // the engine returned unusable individual segment boundaries.
                    if originalRange == nil { originalRange = AudioRange(start: start, end: start + duration) }
                    output.append(TimedTranscriptSegment(id: UUID(), text: text, originalRange: originalRange, language: transcript.language, sourceID: source, isTimingUncertain: true))
                }
            }
            if retainOverlap {
                let keep = min(overlapFrames, audio.count)
                samples = Array(audio.suffix(keep))
                windowStart = start + Double(audio.count - keep) / 16_000
                previousWindowText = raw
                hasNewAudio = false
            } else {
                samples = []; windowSource = nil; previousWindowText = nil; hasNewAudio = false
            }
        }
        for (source, url, original, range) in pieces {
            try Task.checkCancellation()
            if let existing = windowSource, existing != source || abs(range.start - previousEnd) > 0.000_125 {
                try await runWindow(retainOverlap: false)
            }
            var cursor = range.start
            while cursor < range.end {
                if windowSource == nil { windowSource = source; windowStart = cursor }
                if samples.count >= maximumFrames { try await runWindow(retainOverlap: true) }
                let capacity = Double(maximumFrames - samples.count) / 16_000
                let next = min(range.end, cursor + capacity)
                guard next > cursor else { throw TranscriptionError.invalidInput }
                let part = AudioRange(start: cursor, end: next)
                samples += try LocalModelAudioReader.read(url: url, originalRange: original, range: part)
                hasNewAudio = true
                cursor = next
                if samples.count >= maximumFrames { try await runWindow(retainOverlap: true) }
            }
            previousEnd = range.end
            completed += 1
            await progress(TranscriptionProgress(fraction: Double(completed) / Double(pieces.count + 1), processedOriginalTime: range.end))
        }
        try await runWindow(retainOverlap: false)
        await progress(TranscriptionProgress(fraction: 1, processedOriginalTime: nil))
        output.sort { ($0.originalRange?.start ?? .infinity) < ($1.originalRange?.start ?? .infinity) }
        return TranscriptionOutput(inputRevisionID: request.inputRevisionID, segments: output)
    }
}
