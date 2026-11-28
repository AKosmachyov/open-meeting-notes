import Foundation

/// A connection test sends only authentication and a model-list request; it
/// never sends meeting content, follows redirects, or stores response bodies.
struct URLSessionProviderConnectionTester: ProviderConnectionTesting {
    func test(configuration: ProviderConfiguration, secret: String?) async throws -> ProviderConnectionStatus {
        let url = try ProviderEndpoint.url(configuration, path: "models")
        var request = URLRequest(url: url); request.httpMethod = "GET"; request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let secret, !secret.isEmpty {
            guard secret.utf8.count <= 8192, !secret.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw ProviderConfigurationError.invalidCredential }
            if configuration.kind == .claude { request.setValue(secret, forHTTPHeaderField: "x-api-key") }
            else { request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization") }
        }
        if configuration.kind == .claude { request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version") }
        let config = URLSessionConfiguration.ephemeral; config.httpCookieStorage = nil; config.urlCredentialStorage = nil; config.urlCache = nil
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config, delegate: NoProviderRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, http.url == url else { return .invalidResponse }
            switch http.statusCode {
            case 200: break
            case 401, 403: return .unauthorized
            case 429: return .rateLimited
            case 300...399: throw ProviderConfigurationError.untrustedRedirect
            default: return .unavailable
            }
            var body = Data()
            for try await byte in bytes {
                guard body.count < 1_000_000 else { return .invalidResponse }
                body.append(byte)
            }
            guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any], object["data"] is [Any] else { return .invalidResponse }
            return .reachable
        } catch is CancellationError { throw CancellationError() }
        catch let error as ProviderConfigurationError { throw error }
        catch { return .unavailable }
    }
}
private final class NoProviderRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
