import Foundation
import WeSpeakerRuntime

actor WeSpeakerFileEmbedding: SpeakerEmbeddingEngine, SpeakerFileEmbedding {
    nonisolated let space: SpeakerEmbeddingSpace
    private let model: DiarizationModelDescriptor
    private let assets: DiarizationModelAssets
    private let repository: LocalMeetingRepository
    init(model: DiarizationModelDescriptor, assets: DiarizationModelAssets, repository: LocalMeetingRepository) {
        self.model = model; self.assets = assets; self.repository = repository
        space = .init(modelID: model.id, modelVersion: model.version, runtimeVersion: model.runtime, dimension: 256)
    }
    func embed(samples: [Float], sampleRate: Int) async throws -> [Float] {
        guard sampleRate == 16_000, (32_000...160_000).contains(samples.count) else { throw SpeakerIdentityError.invalidEmbedding }
        let use: DiarizationModelAssets.Use
        do { use = try await assets.acquire(model) } catch { throw SpeakerIdentityError.unavailable }
        do {
            let worker = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                let model = try WeSpeakerRuntime(directory: use.directory)
                try Task.checkCancellation()
                let result = try model.embed(samples: samples)
                try Task.checkCancellation()
                return result
            }
            let result = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
            await assets.release(use)
            try SpeakerIdentityMatching.validate(result, space: space)
            return result
        } catch {
            await assets.release(use)
            if error is CancellationError { throw error }
            throw SpeakerIdentityError.unavailable
        }
    }
    func embed(sample: SpeakerVoiceSample) async throws -> [Float] {
        guard let url = try await repository.audioURL(for: sample.relativePath) else { throw SpeakerIdentityError.invalidEnrollment }
        let samples = try LocalModelAudioReader.read(url: url, originalRange: sample.chunkRange, range: sample.sampleRange)
        return try await embed(samples: samples, sampleRate: 16_000)
    }
}
