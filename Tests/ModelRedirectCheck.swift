import Foundation

@main struct ModelRedirectCheck {
    static func main() async throws {
        let url = URL(string: "https://huggingface.co/handy-computer/gigaam-v3-e2e-rnnt-gguf/resolve/f719d70812344f4d0fb8c11c0887b190501a7465/gigaam-v3-e2e-rnnt-Q8_0.gguf")!
        let downloader = URLSessionModelDownloader(redirectHosts: ["huggingface.co"])
        do { let path = try await downloader.download(url, expectedBytes: 273724832) { _, _ in }; await downloader.discard(path); fatalError("untrusted CDN redirect accepted") }
        catch ModelAssetError.untrustedRedirect {}
        print("Untrusted model redirect rejected")
    }
}
