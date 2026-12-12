import Foundation

/// Streams into URLSession's download file. Redirects to signed content URLs get a fresh unauthenticated request.
enum LocalCacheDownload {
    static func fetch(_ remote: DAVEntry, credentials: DAVAccessCredentials, to path: URL, kind: TrafficMeter.Kind = .download,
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
        defer {
            TrafficMeter.record(delegate.received(), kind: kind, account: credentials.connectionID)
            delegate.stopProgress()
            session.invalidateAndCancel()
        }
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
            delegate.finishProgress(bytes)
        } catch let error as URLError {
            if Task.isCancelled || error.code == .cancelled { throw CancellationError() }
            throw DAVProbeError.network(error.errorCode)
        }
    }
}

private final class CacheDownloadDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let endpoint: URL
    let auth: String
    let remote: DAVEntry
    let progress: @Sendable (Int64, Int64?) -> Void
    // Accessed on the serial URLSession delegate queue.
    private var redirects = DAVContentRequest()
    private var byteObservation: NSKeyValueObservation?
    private var observedTask: URLSessionTask?
    private let progressLock = NSLock()
    private var nextReport: TimeInterval = 0
    private var progressEnded = false
    private let pacer = TransferPacer(upload: false)
    private var completeBytes: Int64 = 0
    func received() -> Int64 { progressLock.withLock { max(completeBytes, observedTask?.countOfBytesReceived ?? 0) } }

    init(endpoint: URL, auth: String, remote: DAVEntry, progress: @escaping @Sendable (Int64, Int64?) -> Void) {
        self.endpoint = endpoint
        self.auth = auth
        self.remote = remote
        self.progress = progress
    }

    func stopProgress() {
        progressLock.withLock {
            if !progressEnded, let task = observedTask, (task.response as? HTTPURLResponse)?.statusCode == 200 {
                let expected = task.countOfBytesExpectedToReceive
                progress(task.countOfBytesReceived, remote.size ?? (expected >= 0 ? expected : nil))
            }
            progressEnded = true
            observedTask = nil
        }
        byteObservation?.invalidate()
    }

    func finishProgress(_ bytes: Int64) {
        progressLock.withLock {
            progressEnded = true
            completeBytes = bytes
            progress(bytes, remote.size ?? bytes)
        }
    }

    func request(_ address: URL, authenticated: Bool) -> URLRequest {
        DAVContentRequest.get(address, authorization: authenticated ? auth : nil, etag: remote.etag)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest proposed: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = proposed.url, let authenticated = redirects.follow(url, under: endpoint) else {
            completionHandler(nil); return
        }
        completionHandler(request(url, authenticated: authenticated))
    }

    // download(for:) owns the completion handler and does not deliver didWriteData.
    // Observe the actual task before it starts so the same GET supplies progress and the file.
    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        progressLock.withLock { observedTask = task }
        byteObservation = task.observe(\.countOfBytesReceived, options: [.new]) { [weak self] task, _ in
            guard let self, (task.response as? HTTPURLResponse)?.statusCode == 200, task.countOfBytesReceived > 0 else { return }
            self.pacer.observe(task, bytes: task.countOfBytesReceived)
            let expected = task.countOfBytesExpectedToReceive
            let now = ProcessInfo.processInfo.systemUptime
            self.progressLock.withLock {
                guard !self.progressEnded, now >= self.nextReport else { return }
                self.nextReport = now + 0.15
                self.progress(task.countOfBytesReceived, self.remote.size ?? (expected >= 0 ? expected : nil))
            }
        }
    }
}

/// Rebuild GETs at each hop so a signed CDN URL never receives WebDAV credentials.
struct DAVContentRequest {
    private var count = 0
    private var leftOrigin = false

    mutating func follow(_ url: URL, under endpoint: URL) -> Bool? {
        count += 1
        guard count <= 5, let parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              parts.user == nil, parts.password == nil, parts.fragment == nil, parts.host?.isEmpty == false else { return nil }
        if !leftOrigin, (try? DAVFiles.validateTarget(url, under: endpoint)) != nil { return true }
        guard parts.scheme?.lowercased() == "https" else { return nil }
        leftOrigin = true
        return false
    }

    static func strongTag(_ value: String?) -> String? {
        guard let value, value.utf8.count >= 2, value.hasPrefix("\""), value.hasSuffix("\""),
              value.utf8.dropFirst().dropLast().allSatisfy({ $0 == 33 || (35...126).contains($0) || $0 >= 128 }) else { return nil }
        return value
    }

    static func get(_ address: URL, authorization: String?, etag: String?) -> URLRequest {
        var request = URLRequest(url: address, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let authorization {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
            request.setValue(strongTag(etag), forHTTPHeaderField: "If-Match")
        }
        return request
    }
}
