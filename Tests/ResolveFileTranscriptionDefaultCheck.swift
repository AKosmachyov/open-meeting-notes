import Foundation

@MainActor final class ResolverDefaults: TranscriptionDefaultsStore {
    var value = TranscriptionDefaults.appleSpeech
    func load() throws -> TranscriptionDefaults { value }
    func save(_ value: TranscriptionDefaults) throws { self.value = value }
}
struct ResolverEngine: FileTranscribing {
    let marker: String
    func capabilities() async -> TranscriptionCapabilities { .init(modes: [.file], supportsDiarization: false, languages: .any, languageRestriction: .unsupported, worksOffline: true, checkpoint: .none, availability: .available) }
    func transcribe(_ request: FileTranscriptionRequest, progress: @escaping @Sendable (TranscriptionProgress) async -> Void) async throws -> TranscriptionOutput {
        .init(inputRevisionID: request.inputRevisionID, segments: [.init(id: UUID(), text: marker, originalRange: nil, language: nil)])
    }
}
@main struct ResolveFileTranscriptionDefaultCheck {
    @MainActor static func main() async throws {
        let catalog = try JSONDecoder().decode(ModelCatalog.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
        let item = catalog.models.first { $0.id == "gigaam-v3-rnnt-q8" }!
        let store = ResolverDefaults()
        var inventory = ModelInventory.empty
        var failing = false
        let resolver = ResolveFileTranscriptionDefault(store: store, loadCatalog: { catalog }, loadInventory: {
            if failing { throw ModelAssetError.storage }; return inventory
        }, local: { ResolverEngine(marker: $0) }, apple: { ResolverEngine(marker: "apple") })
        failing = true
        var result = try await resolver()
        precondition(!result.isLocal)
        store.value.fileModelID = item.id
        do { _ = try await resolver(); fatalError("inventory error ignored") } catch ModelAssetError.storage { }
        precondition(store.value.fileModelID == item.id)
        failing = false
        inventory.installed = [.init(modelID: item.id, version: item.version, sha256: item.artifact.sha256, sizeBytes: item.artifact.sizeBytes)]
        result = try await resolver()
        precondition(result.isLocal)
        let request = FileTranscriptionRequest(inputRevisionID: UUID(), chunks: [], activeRange: nil, options: .init(languageHints: [], requireLanguageRestriction: false))
        let output = try await result.engine.transcribe(request) { _ in }
        precondition(output.segments.first?.text == item.id)
        inventory.installed = []
        result = try await resolver()
        precondition(!result.isLocal && store.value.fileModelID == nil)
        print("File default routing checks passed")
    }
}
