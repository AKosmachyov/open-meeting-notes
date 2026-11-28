import Foundation

enum ProcessingDiagnosticEvent: String, Sendable { case completed, cancelled, rejected, failed, retried }
protocol ProcessingDiagnostics: Sendable { func record(_ event: ProcessingDiagnosticEvent) async }
struct FixtureDiagnostics: ProcessingDiagnostics { func record(_ event: ProcessingDiagnosticEvent) async {} }

actor FixtureModelDownloader: ModelDownloading {
    let root: URL
    init(root: URL) { self.root = root }
    func download(_ url: URL, expectedBytes: Int64, progress: @escaping @Sendable (Int64, Int64) async -> Void) async throws -> URL {
        let marker = "/resolve/a14e6c420d56e8472850649b016a486fd0acbe81/"
        guard let range = url.path.range(of: marker) else { throw ModelAssetError.invalidResponse }
        let path = String(url.path[range.upperBound...])
        await progress(expectedBytes, expectedBytes)
        return root.appendingPathComponent(path)
    }
    func discard(_ temporary: URL) async {}
}
@main struct Community1AdapterCheck {
    @MainActor static func main() async throws {
        var known: [UUID: [Float]] = [:]
        let firstWindow = Community1WindowSpeakers.assign([[1, 0], [0, 1]], known: &known)
        let secondWindow = Community1WindowSpeakers.assign([[0.99, 0.01], [0.01, 0.99]], known: &known)
        precondition(firstWindow[0] == secondWindow[0] && firstWindow[1] == secondWindow[1])
        let ambiguous = Community1WindowSpeakers.assign([[1, 0], [1, 0]], known: &known)
        precondition(ambiguous[0] != ambiguous[1] && ambiguous[0] != firstWindow[0] && ambiguous[1] != firstWindow[0])
        guard CommandLine.arguments.count == 4 else { fatalError("catalog model-directory public-wav") }
        let model = try JSONDecoder().decode(ModelCatalog.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))).diarizationModels!.first!
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-community-adapter-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = LocalMeetingRepository(root: root)
        let downloader: any ModelDownloading = ProcessInfo.processInfo.environment["OMN_TEST_NETWORK_DOWNLOAD"] == "1"
            ? URLSessionModelDownloader() : FixtureModelDownloader(root: URL(fileURLWithPath: CommandLine.arguments[2]))
        let objects = LocalModelAssetRepository(root: root, downloader: downloader)
        let assets = ModelAssetService(repository: objects, prepareOwnership: {})
        let group = DiarizationModelAssets(assets: assets)
        let engine = Community1FileDiarizer(model: model, assets: group, repository: repository)
        let missing = await engine.capabilities().availability; precondition(missing == .assetsMissing)
        try await group.install(model) { _, _ in }
        let available = await engine.capabilities().availability; precondition(available == .available)
        let use = try await group.acquire(model)
        do { try await group.remove(model); fatalError("active model removed") } catch ModelAssetError.inUse {}
        await group.release(use)
        let input = UUID(), source = UUID()
        let dir = root.appendingPathComponent("audio/fixture", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[3]), to: dir.appendingPathComponent("audio.wav"))
        let meetingID = UUID()
        try await repository.save(Meeting(id: meetingID, title: "Public fixture", createdAt: .now,
            audio: [.init(id: source, kind: "application", chunks: [.init(id: UUID(), relativePath: "fixture/audio.wav", originalRange: .init(start: 0, end: 155.648))])],
            audioRevisionID: input, activeRange: .init(start: 10, end: 130)))
        let runner = DiarizationJobRunner(store: repository, diagnostics: FixtureDiagnostics())
        let provenance = DiarizationProvenance(modelID: model.id, modelVersion: model.version, runtimeVersion: model.runtime)
        let jobID = try await StartStoredDiarization(repository: repository, store: repository, runner: runner, engine: engine, provenance: provenance)(meetingID: meetingID)
        guard await runner.waitUntilStopped([jobID], timeout: .seconds(120)) else { fatalError("processing did not stop") }
        let reopened = try await LocalMeetingRepository(root: root).list().first!
        guard reopened.diarizationJobs?.last?.state == .completed, let result = reopened.diarizationRevisions?.last else { fatalError("result not published") }
        guard result.sourceAudioRevisionID == input, result.provenance.modelID == model.id, !result.turns.isEmpty,
              result.turns.allSatisfy({ $0.sourceID == source && $0.originalRange.start >= 10 && $0.originalRange.end <= 130 && $0.originalRange.end > $0.originalRange.start }),
              Set(result.turns.compactMap(\.speakerID)).count >= 2 else { fatalError("invalid timed speaker output") }
        let cancelledID = try await StartStoredDiarization(repository: repository, store: repository, runner: runner, engine: engine, provenance: provenance)(meetingID: meetingID)
        try await runner.cancel(meetingID: meetingID, jobID: cancelledID)
        guard await runner.waitUntilStopped([cancelledID], timeout: .seconds(120)) else { fatalError("cancelled worker did not stop") }
        let afterCancel = try await repository.list().first!
        precondition(afterCancel.diarizationJobs?.last?.state == .cancelled && afterCancel.diarizationRevisions?.last == result)
        let secondSource = UUID()
        let separated = try await engine.diarize(.init(inputRevisionID: input, activeRange: nil, chunks: [
            .init(sourceID: source, relativePath: "fixture/audio.wav", originalRange: .init(start: 0, end: 15)),
            .init(sourceID: source, relativePath: "fixture/audio.wav", originalRange: .init(start: 25, end: 40)),
            .init(sourceID: secondSource, relativePath: "fixture/audio.wav", originalRange: .init(start: 0, end: 15))
        ]))
        let firstIDs = Set(separated.turns.filter { $0.sourceID == source && $0.originalRange.end <= 15 }.compactMap(\.speakerID))
        let laterIDs = Set(separated.turns.filter { $0.sourceID == source && $0.originalRange.start >= 25 }.compactMap(\.speakerID))
        let secondIDs = Set(separated.turns.filter { $0.sourceID == secondSource }.compactMap(\.speakerID))
        precondition(!firstIDs.isEmpty && !laterIDs.isEmpty && !secondIDs.isEmpty && firstIDs.isDisjoint(with: laterIDs) && firstIDs.isDisjoint(with: secondIDs))
        precondition(separated.turns.allSatisfy { $0.sourceID != source || $0.originalRange.end <= 15 || $0.originalRange.start >= 25 })
        try await group.remove(model)
        let removed = await engine.capabilities().availability; precondition(removed == .assetsMissing)
        print("Community-1 adapter check passed: \(result.turns.count) turns")
    }
}
