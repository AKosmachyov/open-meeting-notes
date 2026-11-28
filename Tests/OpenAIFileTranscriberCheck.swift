import Foundation
actor RemoteMockClient: ProviderHTTPClient {
    var calls: [URLRequest] = []
    var failAfter: Int?
    var cancelled = false
    func send(_ request: URLRequest, maxResponseBytes: Int) throws -> ProviderHTTPResponse {
        calls.append(request)
        if cancelled { throw NoteGenerationError.cancelled }
        if let failAfter, calls.count > failAfter { return .init(status: 429, data: Data()) }
        return .init(status: 200, data: Data("{\"text\":\"sample speech\"}".utf8))
    }
    func count() -> Int { calls.count }
    func fail(after: Int) { failAfter = after }
    func cancelRequests() { cancelled = true }
}
@main struct OpenAIFileTranscriberCheck {
    static func main() async throws {
        guard CommandLine.arguments.count == 2 else { fatalError("tone CAF") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-remote-fixture-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("audio/fixture"); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[1]), to: folder.appendingPathComponent("tone.caf"))
        let config = ProviderConfiguration(id: UUID(), name: "fixture", kind: .openAICompatible, baseURL: URL(string: "https://api.openai.com/v1")!, model: "gpt-transcribe", credentialID: UUID())
        let first = UUID(), second = UUID(), input = UUID(), client = RemoteMockClient()
        let request = FileTranscriptionRequest(inputRevisionID: input, chunks: [
            .init(relativePath: "fixture/tone.caf", sourceID: first, originalRange: .init(start: 0, end: 2)),
            .init(relativePath: "fixture/tone.caf", sourceID: second, originalRange: .init(start: 3, end: 5))],
            activeRange: .init(start: 0.5, end: 4.5), options: .init(languageHints: ["en-US"], requireLanguageRestriction: false))
        let engine = OpenAIFileTranscriber(configuration: config, secret: "fake", repository: LocalMeetingRepository(root: root), client: client)
        let output = try await engine.transcribe(request) { _ in }
        let count = await client.count()
        precondition(count == 2 && output.inputRevisionID == input && output.segments.count == 2 && output.segments.allSatisfy { $0.isTimingUncertain == true })
        precondition(output.segments[0].originalRange == .init(start: 0.5, end: 2) && output.segments[1].originalRange == .init(start: 3, end: 4.5))
        let maximum = try OpenAIFileTranscriber.wav([Float](repeating: 0, count: 300 * 16_000))
        precondition(maximum.count == 9_600_044 && maximum.count < 25_000_000)
        do { _ = try OpenAIFileTranscriber.wav([Float](repeating: 0, count: 300 * 16_000 + 1)); fatalError("oversize window accepted") } catch TranscriptionError.invalidInput {}
        let failed = RemoteMockClient(); await failed.fail(after: 1)
        let failing = OpenAIFileTranscriber(configuration: config, secret: "fake", repository: LocalMeetingRepository(root: root), client: failed)
        do { _ = try await failing.transcribe(request) { _ in }; fatalError("partial output accepted") } catch TranscriptionError.unavailable {}
        let cancelled = RemoteMockClient(); await cancelled.cancelRequests()
        let cancelling = OpenAIFileTranscriber(configuration: config, secret: "fake", repository: LocalMeetingRepository(root: root), client: cancelled)
        do { _ = try await cancelling.transcribe(request) { _ in }; fatalError("cancellation ignored") } catch TranscriptionError.cancelled {}
        print("Remote source, range, failure and cancellation checks passed")
    }
}
