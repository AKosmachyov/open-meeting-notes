import AVFoundation
import Foundation
actor IdentityFixtureDownloader: ModelDownloading {
    let root: URL
    init(root: URL) { self.root = root }
    func download(_ url: URL, expectedBytes: Int64, progress: @escaping @Sendable (Int64, Int64) async -> Void) async throws -> URL {
        let marker = "/resolve/b358f33f9e268a15aaf4aae0d4e747b82a8499e6/"
        guard let range = url.path.range(of: marker) else { throw ModelAssetError.invalidResponse }
        await progress(expectedBytes, expectedBytes); return root.appendingPathComponent(String(url.path[range.upperBound...]))
    }
    func discard(_ temporary: URL) async {}
}
@main struct SpeakerIdentityIntegrationCheck {
    @MainActor static func main() async throws {
        guard CommandLine.arguments.count == 4 else { fatalError("catalog model-dir manifest") }
        let catalog = try JSONDecoder().decode(ModelCatalog.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
        let model = catalog.speakerIdentityModels!.first!
        let rows = try String(contentsOfFile: CommandLine.arguments[3], encoding: .utf8).split(separator: "\n").map { $0.split(separator: "\t").map(String.init) }
        let first = rows[0], same = rows.first { $0[0] == first[0] && $0[1] != first[1] }!, different = rows.first { $0[0] != first[0] }!
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-identity-integration-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let meetings = LocalMeetingRepository(root: root), profiles = LocalSpeakerEnrollmentStore(root: root), registry = SpeakerIdentityWorkRegistry()
        let downloader: any ModelDownloading = ProcessInfo.processInfo.environment["OMN_TEST_NETWORK_DOWNLOAD"] == "1"
            ? URLSessionModelDownloader() : IdentityFixtureDownloader(root: URL(fileURLWithPath: CommandLine.arguments[2]))
        let assets = ModelAssetService(repository: LocalModelAssetRepository(root: root, downloader: downloader), prepareOwnership: {})
        let group = DiarizationModelAssets(assets: assets); try await group.install(model) { _, _ in }
        let engine = WeSpeakerFileEmbedding(model: model, assets: group, repository: meetings)
        let service = SpeakerIdentityService(meetings: meetings, profiles: profiles, registry: registry, engine: engine)
        let series = UUID(), person = Participant(id: UUID(), name: "Alex"), other = Participant(id: UUID(), name: "Sam")
        try await meetings.saveSeries(.init(id: series, title: "Fixture", participants: [person, other]))
        func create(_ row: [String]) async throws -> (UUID, UUID, UUID) {
            let id = UUID(), source = UUID(), audio = UUID(), speaker = UUID(), revision = UUID()
            let file = URL(fileURLWithPath: row[2]); let av = try AVAudioFile(forReading: file)
            let duration = min(10, Double(av.length) / av.processingFormat.sampleRate)
            let dir = root.appendingPathComponent("audio/\(id.uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: file, to: dir.appendingPathComponent("sample.flac"))
            let range = AudioRange(start: 0, end: duration), path = "\(id.uuidString)/sample.flac"
            let diar = DiarizationRevision(id: revision, sourceAudioRevisionID: audio, originalRange: nil,
                provenance: .init(modelID: "test", modelVersion: "1", runtimeVersion: "test"),
                turns: [.init(id: UUID(), sourceID: source, speakerID: speaker, originalRange: range)])
            try await meetings.save(.init(id: id, title: "Fixture", createdAt: .now,
                audio: [.init(id: source, kind: "application", chunks: [.init(id: UUID(), relativePath: path, originalRange: range)])],
                audioRevisionID: audio, diarizationRevisions: [diar], seriesID: series, participants: [person, other]))
            return (id, revision, speaker)
        }
        let enrollment = try await create(first), probe = try await create(same), otherProbe = try await create(different)
        _ = try await meetings.correctSpeakers(meetingID: enrollment.0, diarizationRevisionID: enrollment.1, expectedRevisionID: nil, correction: .confirmParticipant(speakerID: enrollment.2, participantID: person.id))
        try await service.enroll(meetingID: enrollment.0, speakerID: enrollment.2, participantID: person.id)
        let sameCandidates = try await service.suggestions(meetingID: probe.0, speakerID: probe.2)
        let otherCandidates = try await service.suggestions(meetingID: otherProbe.0, speakerID: otherProbe.2)
        precondition(sameCandidates.count == 1 && sameCandidates[0].participantID == person.id && otherCandidates.count == 1 && sameCandidates[0].score > otherCandidates[0].score)
        let untouched = try await meetings.list().first { $0.id == probe.0 }!
        precondition(untouched.speakerCorrections == nil)
        let oldCorrection = try await meetings.list().first { $0.id == enrollment.0 }!.speakerCorrections!.last!.id
        _ = try await meetings.correctSpeakers(meetingID: enrollment.0, diarizationRevisionID: enrollment.1,
            expectedRevisionID: oldCorrection, correction: .confirmParticipant(speakerID: enrollment.2, participantID: other.id))
        let invalidated = try await service.suggestions(meetingID: probe.0, speakerID: probe.2)
        precondition(invalidated.isEmpty)
        try await service.enroll(meetingID: enrollment.0, speakerID: enrollment.2, participantID: other.id)
        let corrected = try await service.suggestions(meetingID: probe.0, speakerID: probe.2)
        precondition(corrected.count == 1 && corrected[0].participantID == other.id)
        let profilesAfterCorrection = try await profiles.enrollments(seriesID: series)
        precondition(profilesAfterCorrection.count == 1 && profilesAfterCorrection[0].participantID == other.id)
        try await profiles.removeParticipant(seriesID: series, participantID: other.id)
        let afterRemoval = try await service.suggestions(meetingID: probe.0, speakerID: probe.2)
        precondition(afterRemoval.isEmpty)
        print("Speaker identity integration check passed; suggestions stayed unconfirmed")
    }
}
