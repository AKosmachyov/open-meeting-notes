import AVFoundation
import Foundation

private actor FixtureModelRepository: ModelAssetRepository {
    let descriptors: [LocalModelDescriptor]
    let objects: URL
    private(set) var acquired = 0
    private(set) var released = 0
    init(model: DiarizationModelDescriptor, objects: URL) {
        descriptors = model.components.map { model.componentDescriptor($0) }
        self.objects = objects
    }
    func recoverInterruptedWork() throws {}
    func inventory() throws -> ModelInventory {
        .init(schemaVersion: 1, installed: descriptors.map { .init(modelID: $0.id, version: $0.version, sha256: $0.artifact.sha256, sizeBytes: $0.artifact.sizeBytes) }, selectedModelID: nil)
    }
    func install(_ descriptor: LocalModelDescriptor, progress: @escaping @Sendable (Int64, Int64) async -> Void) throws { throw ModelAssetError.unavailable }
    func select(modelID: String?) throws {}
    func acquire(modelID: String) throws -> ModelUseLease {
        guard let item = descriptors.first(where: { $0.id == modelID }) else { throw ModelAssetError.unavailable }
        acquired += 1
        return .init(id: UUID(), modelID: modelID, url: objects.appendingPathComponent(item.artifact.sha256))
    }
    func release(_ lease: ModelUseLease) { released += 1 }
    func remove(modelID: String) throws {}
}

@main struct LiveSpeakerRealModelCheck {
    @MainActor static func main() async throws {
        let args = CommandLine.arguments
        guard args.count == 4 else { fatalError("Expected catalog, object directory, and synthetic audio paths") }
        let catalog = try JSONDecoder().decode(ModelCatalog.self, from: Data(contentsOf: URL(fileURLWithPath: args[1])))
        guard let model = catalog.diarizationModels?.first(where: { $0.id == "community-1-coreml" }) else { fatalError("Missing model descriptor") }
        let repository = FixtureModelRepository(model: model, objects: URL(fileURLWithPath: args[2]))
        let assets = DiarizationModelAssets(assets: ModelAssetService(repository: repository, prepareOwnership: {}))
        let analyzer = Community1LiveSpeakerAnalyzer(model: model, assets: assets)
        guard await analyzer.available() else { fatalError("Model unavailable") }
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: args[3]), commonFormat: .pcmFormatFloat32, interleaved: false)
        guard file.processingFormat.sampleRate == 16_000, file.processingFormat.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else { fatalError("Invalid synthetic audio") }
        try file.read(into: buffer)
        guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { fatalError("Empty synthetic audio") }
        let speech = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        @Sendable func blocks(source: UUID, start: Double) -> [RecordingAudioBlock] {
            (0..<150).map { index in
                let samples = (0..<1_600).map { speech[(index * 1_600 + $0) % speech.count] }
                return .init(sourceID: source, start: start + Double(index) / 10, sampleRate: 16_000, channels: 1, samples: samples.withUnsafeBytes { Data($0) })
            }
        }
        let firstSource = UUID(), secondSource = UUID()
        async let first = analyzer.analyze(blocks(source: firstSource, start: 0))
        async let second = analyzer.analyze(blocks(source: secondSource, start: 20))
        let (a, b) = try await (first, second)
        guard !a.isEmpty, !b.isEmpty,
              a.allSatisfy({ $0.sourceID == firstSource && $0.originalRange.start >= 0 && $0.originalRange.end <= 15 }),
              b.allSatisfy({ $0.sourceID == secondSource && $0.originalRange.start >= 20 && $0.originalRange.end <= 35 }) else { fatalError("Invalid or empty speaker output") }
        let acquisitions = await repository.acquired
        guard acquisitions == model.components.count else { fatalError("Model was acquired more than once") }
        await analyzer.close()
        let releases = await repository.released
        guard releases == acquisitions else { fatalError("Model leases were not released") }
        print("Real live speaker model checks passed: two synthetic sources, reusable model, valid turns, and released leases")
    }
}
