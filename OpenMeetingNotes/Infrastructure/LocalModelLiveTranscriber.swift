import AVFoundation
import Foundation
import TranscribeCpp

/// Runtime work is downstream of the bounded capture handoff; it never writes
/// or controls the durable audio stream.
nonisolated enum LocalModelLiveInfrastructure {
actor Transcriber: LiveTranscribing {
    private let descriptor: LocalModelDescriptor
    private let assets: ModelAssetService
    init(descriptor: LocalModelDescriptor, assets: ModelAssetService) {
        self.descriptor = descriptor; self.assets = assets
    }
    func capabilities() async -> TranscriptionCapabilities {
        let inventory = try? await assets.inventory()
        let installed = inventory?.installed.contains { $0.modelID == descriptor.id && $0.version == descriptor.version && $0.sha256 == descriptor.artifact.sha256 } == true
        return TranscriptionCapabilities(modes: descriptor.modes.contains(.live) ? [.live] : [], supportsDiarization: false,
            languages: .known(Set(descriptor.languages)), languageRestriction: .unsupported, worksOffline: descriptor.id == "nemotron-3.5-asr-q8" ? true : nil,
            checkpoint: .none, availability: installed ? .available : .assetsMissing)
    }
    func start(_ request: LiveTranscriptionRequest) async throws -> any LiveTranscriptionSession {
        guard descriptor.modes.contains(.live) else { throw TranscriptionError.unsupportedMode }
        guard !request.options.requireLanguageRestriction || request.options.languageHints.isEmpty else { throw TranscriptionError.languageRestrictionUnsupported }
        try TranscriptionCapabilityCheck.validateLocalHints(request.options.languageHints, supported: descriptor.languages)
        let lease: ModelUseLease
        do { lease = try await assets.acquire(modelID: descriptor.id) } catch {
            if Task.isCancelled || error is CancellationError { throw TranscriptionError.cancelled }
            throw TranscriptionError.assetsMissing
        }
        guard lease.url.lastPathComponent == descriptor.artifact.sha256 else {
            await assets.release(lease); throw TranscriptionError.assetsMissing
        }
        do {
            try Task.checkCancellation()
            let model = try await Task.detached(priority: .userInitiated) { try Model(path: lease.url.path) }.value
            try Task.checkCancellation()
            guard try model.capabilities.supportsStreaming else { throw TranscriptionError.unsupportedMode }
            let session = try model.session()
            let token = CancellationToken()
            session.setCancellationToken(token)
            // Nemotron rejects explicit language codes; it selects language itself.
            let stream = try session.stream(RunOptions(timestamps: .auto))
            return await Session(stream: stream, token: token, assets: assets, lease: lease)
        } catch {
            await assets.release(lease)
            if Task.isCancelled || error is CancellationError { throw TranscriptionError.cancelled }
            if let typed = error as? TranscriptionError { throw typed }
            throw TranscriptionError.failed
        }
    }
}

/// The native stream must be destroyed before its model-file lease is released,
/// including when the caller drops a session without finishing it.
final class StreamOwner: @unchecked Sendable {
    var stream: TranscribeCpp.Stream?
    let assets: ModelAssetService
    let lease: ModelUseLease
    init(stream: TranscribeCpp.Stream, assets: ModelAssetService, lease: ModelUseLease) {
        self.stream = stream; self.assets = assets; self.lease = lease
    }
    deinit {
        stream = nil
        let assets = assets, lease = lease
        Task { await assets.release(lease) }
    }
}

actor Session: LiveTranscriptionSession {
    nonisolated let results: AsyncThrowingStream<TimedTranscriptSegment, any Error>
    nonisolated private let token: CancellationToken
    private let continuation: AsyncThrowingStream<TimedTranscriptSegment, any Error>.Continuation
    private let assets: ModelAssetService
    private let lease: ModelUseLease
    private let owner: StreamOwner
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private var sourceID: UUID?
    private var end: Double?
    private var closed = false
    private let previewID = UUID()
    private var preview = ""
    private var transcriptText = LiveTranscriptText()

    init(stream: TranscribeCpp.Stream, token: CancellationToken, assets: ModelAssetService, lease: ModelUseLease) async {
        self.owner = StreamOwner(stream: stream, assets: assets, lease: lease); self.token = token; self.assets = assets; self.lease = lease
        let pair = AsyncThrowingStream<TimedTranscriptSegment, any Error>.makeStream(bufferingPolicy: .bufferingOldest(128))
        results = pair.stream; continuation = pair.continuation
    }
    deinit {
        token.cancel()
    }
    func append(_ block: RecordingAudioBlock) async throws {
        guard !closed, block.isValid, sourceID == nil || sourceID == block.sourceID else { throw TranscriptionError.invalidInput }
        if let end, abs(block.start - end) > 2 / block.sampleRate {
            await close(error: .interrupted); throw TranscriptionError.interrupted
        }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: block.sampleRate, channels: block.channels, interleaved: true),
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false) else { throw TranscriptionError.invalidInput }
        if let existing = inputFormat, existing != format { await close(error: .interrupted); throw TranscriptionError.interrupted }
        if converter == nil { inputFormat = format; converter = AVAudioConverter(from: format, to: target) }
        guard let converter, let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(block.frameCount)),
              let bytes = input.mutableAudioBufferList.pointee.mBuffers.mData,
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(ceil(Double(block.frameCount) * 16_000 / block.sampleRate) + 256)) else { throw TranscriptionError.invalidInput }
        input.frameLength = AVAudioFrameCount(block.frameCount)
        block.samples.withUnsafeBytes { if let base = $0.baseAddress { memcpy(bytes, base, $0.count) } }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true; state.pointee = .haveData; return input
        }
        guard error == nil, status != .error, let channel = output.floatChannelData?[0] else { await close(error: .failed); throw TranscriptionError.failed }
        sourceID = block.sourceID; end = block.end
        do {
            if output.frameLength > 0, let stream = owner.stream {
                let update = try stream.feed(Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength))))
                if update.committedChanged || update.tentativeChanged {
                    try publish(stream.text, finished: false)
                }
            }
        } catch {
            let reason: TranscriptionError = token.isCancelled ? .cancelled : (error as? TranscriptionError ?? .failed)
            await close(error: reason); throw reason
        }
    }
    private func publish(_ text: StreamText, finished: Bool) throws {
        let update = transcriptText.consume(committed: text.committed, tentative: text.tentative, finished: finished)
        if !update.saved.isEmpty {
            try emit(update.saved, id: UUID(), final: true)
        }
        // A final result clears the coordinator's preview before the next update.
        if !finished && (preview != update.preview || (!update.saved.isEmpty && !update.preview.isEmpty)) {
            try emit(update.preview, id: previewID, final: false)
        }
        preview = update.preview
    }
    private func emit(_ text: String, id: UUID, final: Bool) throws {
        let item = TimedTranscriptSegment(id: id, text: text, originalRange: nil, language: nil, sourceID: sourceID, isFinal: final)
        guard case .enqueued = continuation.yield(item) else { throw TranscriptionError.interrupted }
    }
    func finish() async throws {
        guard !closed, let stream = owner.stream else { throw TranscriptionError.invalidInput }
        do {
            // Flush delayed converter samples before finalizing the native stream.
            if let converter, let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
               let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 4096) {
                var error: NSError?
                let status = converter.convert(to: output, error: &error) { _, state in state.pointee = .endOfStream; return nil }
                guard error == nil, status != .error else { throw TranscriptionError.failed }
                if output.frameLength > 0, let channel = output.floatChannelData?[0] { _ = try stream.feed(Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))) }
            }
            _ = try stream.finalize()
            try publish(stream.text, finished: true)
            await close(error: nil)
        } catch {
            let reason: TranscriptionError = token.isCancelled ? .cancelled : (error as? TranscriptionError ?? .failed)
            await close(error: reason); throw reason
        }
    }
    nonisolated func cancel() async { token.cancel(); await close(error: .cancelled) }
    private func close(error: TranscriptionError?) async {
        guard !closed else { return }
        closed = true
        if error != nil { _ = owner.stream?.reset() }
        owner.stream = nil; converter = nil
        if let error { continuation.finish(throwing: error) } else { continuation.finish() }
        await assets.release(lease)
    }
}

}

typealias LocalModelLiveTranscriber = LocalModelLiveInfrastructure.Transcriber
