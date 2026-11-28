import Foundation

actor DownloadProgressProbe {
    var values: [Int64] = []
    func record(_ value: Int64) { values.append(value) }
}
@main struct URLSessionModelDownloaderCheck {
    static func main() async throws {
        let expected = Int64(CommandLine.arguments[2])!
        let url = URL(string: CommandLine.arguments[1])!
        let downloader = URLSessionModelDownloader()
        let progress = DownloadProgressProbe()
        precondition(!URLSessionModelDownloader.isAllowed(URL(string: "http://huggingface.co/file")!, hosts: ["huggingface.co"]))
        precondition(!URLSessionModelDownloader.isAllowed(URL(string: "https://evil.example/file")!, hosts: ["huggingface.co"]))
        let temporary = try await downloader.download(url, expectedBytes: expected) { received, _ in await progress.record(received) }
        let size = try FileManager.default.attributesOfItem(atPath: temporary.path)[.size] as! NSNumber
        precondition(size.int64Value == expected)
        for _ in 0..<20 {
            if await progress.values.contains(expected) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let observed = await progress.values
        precondition(observed.contains(expected), "Download progress was not delivered")
        await downloader.discard(temporary)
        precondition(!FileManager.default.fileExists(atPath: temporary.path))
        do { _ = try await downloader.download(url, expectedBytes: expected - 1) { _, _ in }; fatalError("wrong size accepted") }
        catch ModelAssetError.sizeMismatch {} catch ModelAssetError.invalidResponse {}
        let cancelled = Task { try await downloader.download(url, expectedBytes: expected) { _, _ in } }
        cancelled.cancel()
        do { let file = try await cancelled.value; await downloader.discard(file); fatalError("cancelled download succeeded") }
        catch ModelAssetError.cancelled {}
        print("URLSession model download checks passed")
    }
}
