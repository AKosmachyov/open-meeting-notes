import AVFoundation
import CoreMedia
import Foundation
import Speech

nonisolated enum AppleSpeechLiveInfrastructure {
    actor Transcriber: LiveTranscribing {
        private let assets = AppleSpeechAssets()

        func capabilities() async -> TranscriptionCapabilities {
            TranscriptionCapabilities(
                modes: [.live],
                supportsDiarization: false,
                languages: .known(await assets.supportedLanguageIdentifiers()),
                languageRestriction: .hintOnly,
                worksOffline: true,
                checkpoint: .none,
                availability: SpeechTranscriber.isAvailable
                    ? .available : .unavailable
            )
        }

        func start(_ request: LiveTranscriptionRequest) async throws
            -> any LiveTranscriptionSession
        {
            let desired = try request.options.appleSpeechLanguage(
                systemLanguage: Locale.current.identifier
            )
            let localeID: String
            switch await assets.inspect(localeIdentifier: desired, mode: .live)
            {
            case .ready(let id): localeID = id
            case .assetsMissing: throw TranscriptionError.assetsMissing
            case .unsupportedLanguage:
                throw TranscriptionError.unsupportedLanguage
            case .unavailable: throw TranscriptionError.unavailable
            }
            let transcriber = SpeechTranscriber(
                locale: Locale(identifier: localeID),
                preset: .timeIndexedProgressiveTranscription
            )
            guard
                let format = await SpeechAnalyzer.bestAvailableAudioFormat(
                    compatibleWith: [transcriber]),
                format.commonFormat == .pcmFormatInt16, format.channelCount == 1
            else { throw TranscriptionError.unavailable }
            let session = await Session(
                transcriber: transcriber,
                format: format,
                localeID: localeID
            )
            try await session.start(vocabulary: TranscriptionVocabulary.load())
            return session
        }
    }

    actor Session: LiveTranscriptionSession {
        nonisolated let results:
            AsyncThrowingStream<TimedTranscriptSegment, any Error>
        private let resultContinuation:
            AsyncThrowingStream<TimedTranscriptSegment, any Error>.Continuation
        private let inputs: AsyncStream<AnalyzerInput>
        private let inputContinuation: AsyncStream<AnalyzerInput>.Continuation
        private let converter: AnalyzerInputConverter
        private let transcriber: SpeechTranscriber
        private let analyzer: SpeechAnalyzer
        private let localeID: String
        private var sourceID: UUID?
        private var lastEnd = 0.0
        private enum Lifecycle { case open, finishing, finished }
        private var lifecycle: Lifecycle = .open
        private var resultTask: Task<Void, Never>?

        init(
            transcriber: SpeechTranscriber,
            format: AVAudioFormat,
            localeID: String
        ) async {
            self.transcriber = transcriber
            self.analyzer = SpeechAnalyzer(modules: [transcriber])
            self.converter = AnalyzerInputConverter(analyzerFormat: format)
            self.localeID = localeID
            let resultPair = AsyncThrowingStream<
                TimedTranscriptSegment, any Error
            >.makeStream(bufferingPolicy: .bufferingOldest(128))
            results = resultPair.stream
            resultContinuation = resultPair.continuation
            let inputPair = AsyncStream<AnalyzerInput>.makeStream(
                bufferingPolicy: .bufferingOldest(64)
            )
            inputs = inputPair.stream
            inputContinuation = inputPair.continuation
        }

        func start(vocabulary: [String]) async throws {
            if !vocabulary.isEmpty {
                let context = AnalysisContext()
                context.contextualStrings = [.general: vocabulary]
                try await analyzer.setContext(context)
            }
            let continuation = resultContinuation
            let transcriber = self.transcriber
            let localeID = self.localeID
            resultTask = Task {
                do {
                    for try await result in transcriber.results {
                        let start = result.range.start.seconds
                        let end = result.range.end.seconds
                        let range: AudioRange? =
                            start.isFinite && end.isFinite && start >= 0
                                && end >= start
                            ? AudioRange(start: start, end: end) : nil
                        let item = TimedTranscriptSegment(
                            id: UUID(),
                            text: String(result.text.characters),
                            originalRange: range,
                            language: localeID,
                            sourceID: self.sourceID,
                            isFinal: result.isFinal
                        )
                        if case .dropped = continuation.yield(item) {
                            continuation.finish(
                                throwing: TranscriptionError.interrupted
                            )
                            await self.cancel()
                            return
                        }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: TranscriptionError.cancelled)
                } catch {
                    continuation.finish(throwing: TranscriptionError.failed)
                }
            }
            do { try await analyzer.start(inputSequence: inputs) } catch {
                resultTask?.cancel()
                resultContinuation.finish(throwing: TranscriptionError.failed)
                throw TranscriptionError.failed
            }
        }

        func append(_ block: RecordingAudioBlock) async throws {
            guard lifecycle == .open, block.isValid,
                sourceID == nil || sourceID == block.sourceID,
                block.start >= lastEnd - 0.000001
            else { throw TranscriptionError.invalidInput }
            sourceID = block.sourceID
            let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: block.sampleRate,
                channels: AVAudioChannelCount(block.channels),
                interleaved: true
            )!
            guard
                let buffer = AVAudioPCMBuffer(
                    pcmFormat: format,
                    frameCapacity: AVAudioFrameCount(block.frameCount)
                ),
                let target = buffer.mutableAudioBufferList.pointee.mBuffers
                    .mData
            else { throw TranscriptionError.invalidInput }
            buffer.frameLength = AVAudioFrameCount(block.frameCount)
            block.samples.withUnsafeBytes { bytes in
                if let base = bytes.baseAddress {
                    memcpy(target, base, bytes.count)
                }
            }
            do {
                let time = AVAudioTime(
                    sampleTime: AVAudioFramePosition(
                        (block.start * block.sampleRate).rounded()
                    ),
                    atRate: block.sampleRate
                )
                for input in try converter.convert(buffer, at: time) {
                    switch inputContinuation.yield(input) {
                    case .enqueued: break
                    case .dropped, .terminated:
                        resultContinuation.finish(
                            throwing: TranscriptionError.interrupted
                        )
                        await cancel()
                        throw TranscriptionError.interrupted
                    @unknown default:
                        resultContinuation.finish(
                            throwing: TranscriptionError.interrupted
                        )
                        await cancel()
                        throw TranscriptionError.interrupted
                    }
                }
                lastEnd = block.end
            } catch let error as TranscriptionError { throw error } catch {
                await cancel()
                throw TranscriptionError.failed
            }
        }

        func finish() async throws {
            guard lifecycle == .open else {
                throw TranscriptionError.invalidInput
            }
            lifecycle = .finishing
            do {
                for input in try converter.flush() {
                    guard case .enqueued = inputContinuation.yield(input) else {
                        throw TranscriptionError.interrupted
                    }
                }
                inputContinuation.finish()
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                await resultTask?.value
                guard lifecycle == .finishing else {
                    throw TranscriptionError.cancelled
                }
                lifecycle = .finished
            } catch {
                await analyzer.cancelAndFinishNow()
                if let error = error as? TranscriptionError,
                    error == .interrupted
                {
                    lifecycle = .finished
                    resultContinuation.finish(throwing: error)
                    throw error
                }
                if lifecycle == .finished || error is CancellationError {
                    resultContinuation.finish(
                        throwing: TranscriptionError.cancelled
                    )
                    throw TranscriptionError.cancelled
                }
                lifecycle = .finished
                resultContinuation.finish(throwing: TranscriptionError.failed)
                throw TranscriptionError.failed
            }
        }

        func cancel() async {
            guard lifecycle != .finished else { return }
            lifecycle = .finished
            inputContinuation.finish()
            resultContinuation.finish(throwing: TranscriptionError.cancelled)
            await analyzer.cancelAndFinishNow()
            resultTask?.cancel()
        }
    }
}

typealias AppleSpeechLiveTranscriber = AppleSpeechLiveInfrastructure.Transcriber
