import CryptoKit
import Darwin
import Foundation

/// The owning cache holds its per-resource file lock throughout a request and final publication.
struct DownloadCheckpoint {
    struct Proof: Codable, Equatable {
        let etag: String
        let length: Int64
        let md5: Data
    }

    let part: URL
    let journal: URL

    init(directory: URL, transfer: UUID) {
        let base = directory.appendingPathComponent("resume-" + transfer.uuidString)
        part = base.appendingPathExtension("part")
        journal = base.appendingPathExtension("json")
    }

    func clear() {
        _ = Darwin.unlink(journal.path)
        _ = Darwin.unlink(part.path)
    }

    static func transferID(for url: URL) -> UUID? {
        guard ["part", "json"].contains(url.pathExtension) else { return nil }
        let stem = url.deletingPathExtension().lastPathComponent
        guard stem.hasPrefix("resume-") else { return nil }
        return UUID(uuidString: String(stem.dropFirst(7)))
    }

    func read(tag: String, size: Int64) -> (Proof, Int64)? {
        var meta = stat(), payload = stat()
        guard lstat(journal.path, &meta) == 0, Self.privateFile(meta), meta.st_size <= 8192,
              lstat(part.path, &payload) == 0, Self.privateFile(payload),
              payload.st_size > 0, payload.st_size <= size,
              let data = try? Data(contentsOf: journal), let proof = try? JSONDecoder().decode(Proof.self, from: data),
              proof.etag == tag, proof.length == size, proof.md5.count == 16 else { return nil }
        return (proof, payload.st_size)
    }

    static func privateFile(_ info: stat) -> Bool {
        (info.st_mode & S_IFMT) == S_IFREG && info.st_uid == getuid() && info.st_nlink == 1
    }

    func save(_ proof: Proof) throws {
        try JSONEncoder().encode(proof).write(to: journal, options: .atomic)
        guard chmod(journal.path, 0o600) == 0 else { throw FileCacheError.unavailable }
    }
}

private enum RangeFailure: Error { case requireFullCopy }

enum ResumableDownload {
    /// A fresh, complete GET is the fallback for an ignored range, an ambiguous representation, or an invalid checkpoint.
    static func fetch(_ remote: DAVEntry, credentials: DAVAccessCredentials, checkpoint: DownloadCheckpoint,
                      to destination: URL, progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws {
        try DAVFiles.validateTarget(remote.url, under: credentials.endpoint)
        guard !credentials.username.isEmpty, !credentials.username.contains(":"), !credentials.password.isEmpty else {
            throw DAVProbeError.invalidCredentials
        }
        guard let tag = DAVContentRequest.strongTag(remote.etag), let size = remote.size, size > 0 else {
            checkpoint.clear()
            try await LocalCacheDownload.fetch(remote, credentials: credentials, to: destination, progress: progress)
            return
        }

        let saved = checkpoint.read(tag: tag, size: size)
        if saved == nil { checkpoint.clear() }
        var expected = saved?.0
        do {
            if saved?.1 != size {
                let worker = RangeReceiver(remote: remote, credentials: credentials, expected: expected, tag: tag, size: size,
                                           offset: saved?.1 ?? 0, checkpoint: checkpoint, progress: progress)
                if let received = try await worker.run() {
                    if let expected, expected != received { throw RangeFailure.requireFullCopy }
                    expected = received
                }
            }
            if let expected {
                guard try await matchesContent(of: checkpoint.part, md5: expected.md5) else { throw RangeFailure.requireFullCopy }
            }
            try Task.checkCancellation()
            try FileManager.default.moveItem(at: checkpoint.part, to: destination)
            checkpoint.clear()
        } catch is RangeFailure {
            checkpoint.clear()
            try Task.checkCancellation()
            try await LocalCacheDownload.fetch(remote, credentials: credentials, to: destination, progress: progress)
            if let expected {
                do {
                    guard try await matchesContent(of: destination, md5: expected.md5) else { throw FileCacheError.remoteChanged }
                } catch {
                    _ = Darwin.unlink(destination.path)
                    throw error
                }
            }
        } catch {
            // A network drop, pause or process exit leaves only a private, verifiable prefix eligible for reuse.
            if checkpoint.read(tag: tag, size: size) == nil { checkpoint.clear() }
            throw error
        }
    }

    private static func matchesContent(of url: URL, md5: Data) async throws -> Bool {
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw FileCacheError.unavailable }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var digest = Insecure.MD5()
        while true {
            try Task.checkCancellation()
            guard let data = try file.read(upToCount: 1 << 20), !data.isEmpty else { break }
            digest.update(data: data)
        }
        return Data(digest.finalize()) == md5
    }
}

private final class RangeReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias Proof = DownloadCheckpoint.Proof
    private let remote: DAVEntry
    private let pacer = TransferPacer(upload: false)
    private let credentials: DAVAccessCredentials
    private let tag: String
    private let size: Int64
    private let checkpoint: DownloadCheckpoint
    private let progress: @Sendable (Int64, Int64?) -> Void
    private let offset: Int64
    private var bytes: Int64 = 0
    private var expected: Proof?
    private var redirects = DAVContentRequest()
    private var redirectedDigest: Data?
    private var usingWebDAVCredentials = true
    private var output: FileHandle?
    private var failure: Error?
    private var nextReport: TimeInterval = 0
    private var result: CheckedContinuation<Proof?, Error>?

    init(remote: DAVEntry, credentials: DAVAccessCredentials, expected: Proof?, tag: String, size: Int64,
         offset: Int64, checkpoint: DownloadCheckpoint, progress: @escaping @Sendable (Int64, Int64?) -> Void) {
        self.remote = remote
        self.credentials = credentials
        self.tag = tag
        self.size = size
        self.checkpoint = checkpoint
        self.progress = progress
        self.offset = offset
        self.expected = expected
    }

    func run() async throws -> Proof? {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 90
        config.timeoutIntervalForResource = 7 * 24 * 60 * 60
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        // Store the completion before the task starts. Cancellation of a suspended task may complete immediately.
        let gate = RangeCancellation()
        defer { session.finishTasksAndInvalidate() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                result = continuation
                let task = session.dataTask(with: request(remote.url, authenticated: true))
                gate.start(task)
            }
        } onCancel: { gate.cancel() }
    }

    private func request(_ url: URL, authenticated: Bool) -> URLRequest {
        let auth = authenticated ? "Basic " + Data((credentials.username + ":" + credentials.password).utf8).base64EncodedString() : nil
        var request = DAVContentRequest.get(url, authorization: auth, etag: tag)
        if offset > 0 {
            request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
            if authenticated { request.setValue(tag, forHTTPHeaderField: "If-Range") }
        }
        return request
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest proposed: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = proposed.url, let authenticated = redirects.follow(url, under: credentials.endpoint) else {
            failure = DAVProbeError.redirect
            completionHandler(nil); return
        }
        let fromAuthenticatedOrigin = usingWebDAVCredentials
        usingWebDAVCredentials = authenticated
        if fromAuthenticatedOrigin, Pan123WebDAV.recognizes(credentials.endpoint), let source = response.url,
           (try? DAVFiles.validateTarget(source, under: credentials.endpoint)) != nil, !authenticated {
            // Observed on 123's signed redirect. Never treat an opaque WebDAV ETag as a hash.
            // Accept the path hint only with the origin's matching strong ETag and verify the entire payload against it.
            guard response.value(forHTTPHeaderField: "ETag") == tag else {
                if offset > 0 { failure = RangeFailure.requireFullCopy; completionHandler(nil); return }
                completionHandler(request(url, authenticated: false)); return
            }
            let component = url.deletingLastPathComponent().lastPathComponent
            if component.utf8.count == 32, component.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) || (65...70).contains($0) }) {
                var digest = Data()
                for i in stride(from: 0, to: 32, by: 2) {
                    let start = component.index(component.startIndex, offsetBy: i)
                    if let value = UInt8(component[start..<component.index(start, offsetBy: 2)], radix: 16) { digest.append(value) }
                }
                redirectedDigest = digest
            }
        }
        completionHandler(request(url, authenticated: authenticated))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        do {
            if let failure { throw failure }
            guard let http = response as? HTTPURLResponse else { throw DAVFileError.malformed }
            switch http.statusCode {
            case 200, 206: break
            case 412 where offset > 0, 416 where offset > 0: throw RangeFailure.requireFullCopy
            case 412: throw FileCacheError.remoteChanged
            case 300..<400: throw DAVProbeError.redirect
            default: throw DAVProbeError.http(http.statusCode)
            }
            let partial = http.statusCode == 206
            let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity"
            guard encoding == "identity" else { throw RangeFailure.requireFullCopy }
            let count = partial ? size - offset : size
            let contentLength = http.value(forHTTPHeaderField: "Content-Length")
            guard contentLength == nil || contentLength.flatMap(Int64.init) == count else {
                if partial { throw RangeFailure.requireFullCopy }
                throw FileCacheError.wrongLength
            }
            let tagMatches = http.value(forHTTPHeaderField: "ETag") == tag
            if partial {
                guard offset > 0, let expected,
                      http.value(forHTTPHeaderField: "Content-Range")?.lowercased() == "bytes \(offset)-\(size - 1)/\(size)",
                      redirectedDigest.map({ $0 == expected.md5 }) ?? tagMatches else { throw RangeFailure.requireFullCopy }
                bytes = offset
            } else {
                // A 200 response to Range replaces the checkpoint from byte zero.
                checkpoint.clear()
                let header = http.value(forHTTPHeaderField: "Content-MD5").flatMap { Data(base64Encoded: $0) }
                let digest = redirectedDigest ?? (tagMatches ? header : nil)
                expected = digest.flatMap { $0.count == 16 ? Proof(etag: tag, length: size, md5: $0) : nil }
                bytes = 0
            }

            let flags = O_CLOEXEC | O_NOFOLLOW | O_WRONLY | (partial ? O_APPEND : O_CREAT | O_EXCL)
            let fd = Darwin.open(checkpoint.part.path, flags, 0o600)
            guard fd >= 0 else { throw FileCacheError.unavailable }
            output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var stat = Darwin.stat()
            guard fstat(fd, &stat) == 0, DownloadCheckpoint.privateFile(stat), stat.st_size == bytes else {
                throw RangeFailure.requireFullCopy
            }
            if !partial, let expected { try checkpoint.save(expected) }
            progress(bytes, size)
            completionHandler(.allow)
        } catch {
            failure = error; completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        pacer.observe(dataTask, bytes: dataTask.countOfBytesReceived)
        guard failure == nil, let output else { return }
        do {
            guard Int64(data.count) <= size - bytes else { throw RangeFailure.requireFullCopy }
            try output.write(contentsOf: data)
            bytes += Int64(data.count)
            let now = ProcessInfo.processInfo.systemUptime
            if now >= nextReport { progress(bytes, size); nextReport = now + 0.15 }
        } catch {
            failure = error; dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        TrafficMeter.record(task.countOfBytesReceived, kind: .download, account: credentials.connectionID)
        do {
            try output?.close()
            if let failure { throw failure }
            if let error = error as? URLError {
                if error.code == .cancelled { throw CancellationError() }
                throw DAVProbeError.network(error.errorCode)
            }
            if let error { throw error }
            guard output != nil, bytes == size else { throw FileCacheError.wrongLength }
            progress(bytes, size)
            result?.resume(returning: expected)
        } catch { result?.resume(throwing: error) }
        result = nil
    }
}

private final class RangeCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var task: URLSessionDataTask?

    func start(_ task: URLSessionDataTask) {
        lock.withLock {
            self.task = task
            task.resume()
            if cancelled { task.cancel() }
        }
    }

    func cancel() {
        lock.withLock { cancelled = true; task?.cancel() }
    }
}
