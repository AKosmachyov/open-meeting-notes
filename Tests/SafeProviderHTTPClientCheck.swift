import Foundation
@main struct SafeProviderHTTPClientCheck {
    static func main() async throws {
        guard CommandLine.arguments.count == 3 else { fatalError("port and marker directory") }
        let base = "http://127.0.0.1:\(CommandLine.arguments[1])"
        let client = SafeProviderHTTPClient()
        func request(_ path: String) -> URLRequest { var request = URLRequest(url: URL(string: base + path)!); request.httpMethod = "POST"; request.httpBody = Data("synthetic".utf8); request.setValue("Bearer fake", forHTTPHeaderField: "Authorization"); return request }
        do { _ = try await client.send(request("/redirect"), maxResponseBytes: 1000); fatalError("redirect accepted") } catch NoteGenerationError.remoteFailure {}
        precondition(!FileManager.default.fileExists(atPath: URL(fileURLWithPath: CommandLine.arguments[2]).appendingPathComponent("post-followed").path))
        let task = Task { try await client.send(request("/slow"), maxResponseBytes: 1000) }
        try await Task.sleep(for: .milliseconds(100)); task.cancel()
        do { _ = try await task.value; fatalError("cancellation ignored") } catch NoteGenerationError.cancelled {}
        print("Provider POST redirect and cancellation checks passed")
    }
}
