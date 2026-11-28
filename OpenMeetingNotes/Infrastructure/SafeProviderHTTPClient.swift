import Foundation

/// Ephemeral, bounded network client. Redirects are refused so credentials
/// and meeting content cannot be forwarded to another destination.
struct SafeProviderHTTPClient: ProviderHTTPClient {
    func send(_ request: URLRequest, maxResponseBytes: Int) async throws -> ProviderHTTPResponse {
        guard maxResponseBytes > 0 else { throw NoteGenerationError.invalidInput }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil; config.urlCredentialStorage = nil; config.urlCache = nil
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = request.timeoutInterval
        config.timeoutIntervalForResource = max(90, request.timeoutInterval)
        let session = URLSession(configuration: config, delegate: RefuseRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, http.url == request.url else { throw NoteGenerationError.invalidResponse }
            if (300...399).contains(http.statusCode) { throw NoteGenerationError.remoteFailure }
            var data = Data()
            for try await byte in bytes {
                guard data.count < maxResponseBytes else { throw NoteGenerationError.invalidResponse }
                data.append(byte)
            }
            return .init(status: http.statusCode, data: data)
        } catch is CancellationError { throw NoteGenerationError.cancelled }
        catch let error as NoteGenerationError { throw error }
        catch { if Task.isCancelled { throw NoteGenerationError.cancelled }; throw NoteGenerationError.remoteFailure }
    }
}
private final class RefuseRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
}
