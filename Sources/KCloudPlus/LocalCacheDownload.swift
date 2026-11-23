import Foundation

/// Streams into URLSession's download file. Redirects to signed content URLs get a fresh unauthenticated request.
enum LocalCacheDownload {
    static func fetch(_ remote: DAVEntry, credentials: DAVAccessCredentials, to path: URL,
                      progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws {
        try DAVFiles.validateTarget(remote.url, under: credentials.endpoint)
        guard !credentials.username.isEmpty, !credentials.username.contains(":"), !credentials.password.isEmpty else {
            throw DAVProbeError.invalidCredentials
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 90
        configuration.timeoutIntervalForResource = 7 * 24 * 60 * 60
        let auth = "Basic " + Data("\(credentials.username):\(credentials.password)".utf8).base64EncodedString()
        let delegate = CacheDownloadDelegate(endpoint: credentials.endpoint, auth: auth, remote: remote, progress: progress)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let request = delegate.request(remote.url, authenticated: true)
            progress(0, remote.size)
            let (temporary, response) = try await session.download(for: request)
            defer { try? FileManager.default.removeItem(at: temporary) }
            guard let http = response as? HTTPURLResponse else { throw DAVFileError.malformed }
            switch http.statusCode {
            case 200: break
            case 300..<400: throw DAVProbeError.redirect
            case 412: throw FileCacheError.remoteChanged
            default: throw DAVProbeError.http(http.statusCode)
            }
            let bytes = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init)
            guard let bytes, remote.size == nil || bytes == remote.size,
                  http.expectedContentLength < 0 || bytes == http.expectedContentLength else {
                throw FileCacheError.wrongLength
            }
            try Task.checkCancellation()
            try FileManager.default.moveItem(at: temporary, to: path)
            progress(bytes, remote.size ?? bytes)
        } catch let error as URLError {
            if Task.isCancelled || error.code == .cancelled { throw CancellationError() }
            throw DAVProbeError.network(error.errorCode)
        }
    }
}

private final class CacheDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let endpoint: URL
    let auth: String
    let remote: DAVEntry
    let progress: @Sendable (Int64, Int64?) -> Void
    // Accessed on the serial URLSession delegate queue.
    private var redirects = 0
    private var leftOrigin = false

    init(endpoint: URL, auth: String, remote: DAVEntry, progress: @escaping @Sendable (Int64, Int64?) -> Void) {
        self.endpoint = endpoint
        self.auth = auth
        self.remote = remote
        self.progress = progress
    }

    func request(_ address: URL, authenticated: Bool) -> URLRequest {
        var request = URLRequest(url: address, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if authenticated {
            request.setValue(auth, forHTTPHeaderField: "Authorization")
            if let tag = remote.etag, tag.utf8.count >= 2, tag.hasPrefix("\""), tag.hasSuffix("\""),
               tag.utf8.dropFirst().dropLast().allSatisfy({ $0 == 33 || (35...126).contains($0) || $0 >= 128 }) {
                request.setValue(tag, forHTTPHeaderField: "If-Match")
            }
        }
        return request
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest proposed: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        redirects += 1
        guard redirects <= 5, let url = proposed.url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              parts.user == nil, parts.password == nil, parts.fragment == nil, parts.host?.isEmpty == false else {
            completionHandler(nil); return
        }
        if !leftOrigin, (try? DAVFiles.validateTarget(url, under: endpoint)) != nil {
            completionHandler(request(url, authenticated: true))
        } else if parts.scheme?.lowercased() == "https" {
            leftOrigin = true
            completionHandler(request(url, authenticated: false))
        } else {
            completionHandler(nil)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        progress(totalBytesWritten, remote.size ?? (totalBytesExpectedToWrite >= 0 ? totalBytesExpectedToWrite : nil))
    }
}
