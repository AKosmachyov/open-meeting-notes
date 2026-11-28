import AVFoundation
import Community1Runtime
import Foundation

/// Uses the same local diarization model as the final pass on short, bounded
/// capture windows. IDs deliberately have no meaning outside one invocation.
actor Community1LiveSpeakerAnalyzer: LiveSpeakerAnalyzing {
    private let model: DiarizationModelDescriptor
    private let assets: DiarizationModelAssets
    private var use: DiarizationModelAssets.Use?
    private var preparing: Task<DiarizationModelAssets.Use, Error>?
    private var pipeline: Community1DiarizationPipeline?
    private var closed = false

    init(model: DiarizationModelDescriptor, assets: DiarizationModelAssets) {
        self.model = model; self.assets = assets
    }
    func available() async -> Bool { await assets.isInstalled(model) }

    func analyze(_ blocks: [RecordingAudioBlock]) async throws -> [SpeakerTurn] {
        guard let first = blocks.first, let last = blocks.last,
              first.isValid, last.end > first.start,
              blocks.allSatisfy({ $0.isValid && $0.sourceID == first.sourceID && $0.sampleRate == first.sampleRate && $0.channels == first.channels }) else {
            throw DiarizationError.invalidInput
        }
        let samples = try LiveSpeakerAudioConverter.convert(blocks)
        guard !samples.isEmpty else { return [] }
        guard !closed else { throw DiarizationError.cancelled }
        if use == nil {
            if preparing == nil {
                let assets = assets, model = model
                preparing = Task { try await assets.acquire(model) }
            }
            let acquired = try await preparing!.value
            // The actor can be re-entered while a second source awaits loading.
            if use == nil { use = acquired }
            preparing = nil
        }
        guard !closed, let use else { throw DiarizationError.cancelled }
        if pipeline == nil { pipeline = try Community1DiarizationPipeline.fromLocal(directory: use.directory) }
        guard let pipeline else { throw DiarizationError.unavailable }
        try Task.checkCancellation()
        // This pipeline is not thread-safe. Actor isolation serializes windows
        // from both sources; capture and its durable writer remain independent.
        let output = try pipeline.diarize(audio: samples, sampleRate: 16_000, progressHandler: { _, _ in !Task.isCancelled })
        try Task.checkCancellation()
        var ids: [Int: UUID] = [:], turns: [SpeakerTurn] = []
        for item in output.segments {
            let a = first.start + max(0, Double(item.startTime))
            let b = min(last.end, first.start + Double(item.endTime))
            guard item.speakerId >= 0, a.isFinite, b.isFinite, b > a, a >= first.start, b <= last.end else { continue }
            let id = ids[item.speakerId] ?? UUID(); ids[item.speakerId] = id
            turns.append(.init(id: UUID(), sourceID: first.sourceID, speakerID: id, originalRange: .init(start: a, end: b)))
        }
        return turns
    }

    func close() async {
        guard !closed else { return }
        closed = true
        pipeline = nil
        if let use { self.use = nil; await assets.release(use) }
    }

}
