import Foundation

/// Ephemeral, unauthenticated download. Redirects are restricted to known
/// HTTPS artifact hosts and every byte is verified by the asset repository.
actor URLSessionModelDownloader: ModelDownloading {
    private let redirectHosts: Set<String>
    private var ownedTemporaryFiles: Set<URL> = []

    init(redirectHosts: Set<String> = ["huggingface.co", "us.aws.cdn.hf.co"]) {
        self.redirectHosts = redirectHosts
    }

    func download(_ url: URL, expectedBytes: Int64,
                  progress: @escaping @Sendable (Int64, Int64) async -> Void) async throws -> URL {
        guard expectedBytes > 0, Self.isAllowed(url, hosts: redirectHosts) else { throw ModelAssetError.untrustedRedirect }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let delegate = ModelDownloadDelegate(allowedHosts: redirectHosts, expectedBytes: expectedBytes, progress: progress)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        do {
            let location = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    delegate.start(session: session, request: URLRequest(url: url), continuation: continuation)
                }
            } onCancel: { delegate.cancel() }
            if Task.isCancelled { try? FileManager.default.removeItem(at: location); throw ModelAssetError.cancelled }
            ownedTemporaryFiles.insert(location)
            return location
        } catch {
            if let typed = error as? ModelAssetError { throw typed }
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw ModelAssetError.cancelled }
            throw ModelAssetError.downloadFailed
        }
    }

    func discard(_ temporary: URL) {
        guard ownedTemporaryFiles.remove(temporary) != nil else { return }
        try? FileManager.default.removeItem(at: temporary)
    }

    nonisolated static func isAllowed(_ url: URL, hosts: Set<String>) -> Bool {
        url.scheme?.lowercased() == "https" && url.host.map { hosts.contains($0.lowercased()) } == true &&
            (url.port == nil || url.port == 443) && url.user == nil && url.password == nil && url.fragment == nil
    }
}

private final class ModelDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let allowedHosts: Set<String>
    private let expectedBytes: Int64
    private let report: @Sendable (Int64, Int64) async -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, any Error>?
    private var task: URLSessionDownloadTask?
    private var resultURL: URL?
    private var storedError: ModelAssetError?
    private var cancelled = false

    init(allowedHosts: Set<String>, expectedBytes: Int64, progress: @escaping @Sendable (Int64, Int64) async -> Void) {
        self.allowedHosts = allowedHosts; self.expectedBytes = expectedBytes; report = progress
    }
    func start(session: URLSession, request: URLRequest, continuation: CheckedContinuation<URL, any Error>) {
        let task = session.downloadTask(with: request)
        lock.lock()
        self.continuation = continuation
        self.task = task
        let shouldCancel = cancelled
        lock.unlock()
        if shouldCancel { task.cancel() } else { task.resume() }
    }
    func cancel() {
        lock.lock(); cancelled = true; let task = self.task; lock.unlock()
        task?.cancel()
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let url = request.url, URLSessionModelDownloader.isAllowed(url, hosts: allowedHosts) else {
            lock.lock(); storedError = .untrustedRedirect; lock.unlock()
            completionHandler(nil); return
        }
        completionHandler(request)
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > expectedBytes || (totalBytesExpectedToWrite > 0 && totalBytesExpectedToWrite != expectedBytes) {
            lock.lock(); if storedError == nil { storedError = .sizeMismatch }; lock.unlock()
            downloadTask.cancel(); return
        }
        let callback = report, expected = expectedBytes
        Task { await callback(totalBytesWritten, expected) }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let response = downloadTask.response as? HTTPURLResponse, response.statusCode == 200,
              let url = response.url, URLSessionModelDownloader.isAllowed(url, hosts: allowedHosts),
              response.expectedContentLength < 0 || response.expectedContentLength == expectedBytes else {
            lock.lock(); if storedError == nil { storedError = .invalidResponse }; lock.unlock(); return
        }
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("omn-model-download-\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: location, to: destination)
            lock.lock(); resultURL = destination; lock.unlock()
        } catch {
            lock.lock(); storedError = .storage; lock.unlock()
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        let url = resultURL, failure = storedError, wasCancelled = cancelled
        lock.unlock()
        guard let continuation else { if let url { try? FileManager.default.removeItem(at: url) }; return }
        if let failure { if let url { try? FileManager.default.removeItem(at: url) }; continuation.resume(throwing: failure) }
        else if wasCancelled || (error as? URLError)?.code == .cancelled {
            if let url { try? FileManager.default.removeItem(at: url) }
            continuation.resume(throwing: ModelAssetError.cancelled)
        } else if error != nil || url == nil {
            if let url { try? FileManager.default.removeItem(at: url) }
            continuation.resume(throwing: ModelAssetError.downloadFailed)
        } else { continuation.resume(returning: url!) }
    }
}
