import CryptoKit
import Foundation

enum ManagedUploadError: LocalizedError {
    case localFile
    case sourceRemoved
    case stage(String, DAVProbeError)
    case rename(String)
    case changed
    case temporaryCollision
    case verification
    case finalVerification(String?)
    case cleanup(Error, String)

    var errorDescription: String? {
        switch self {
        case .stage(tr("发送文件数据"), .http(400)):
            return tr("云端拒绝了文件数据（HTTP 400）。请保留本地文件，检查网络后重试。")
        case .stage(let name, let failure): return tr("在“\(name)”阶段，\(failure.localizedDescription)")
        case .rename(let reason): return tr("\(reason) 可在传输中心选择“更名后重试…”，本地文件名会保留。")
        case .localFile: return tr("无法读取选中的本地文件。")
        case .sourceRemoved: return tr("源文件已移走或移除，本次上传已停止。")
        case .changed: return tr("上传期间本地文件发生了变化，请重新选择文件。")
        case .temporaryCollision: return tr("远端暂存名称发生冲突，请重新上传。")
        case .verification: return tr("服务器报告的暂存文件大小与本地不符或未提供大小，本次上传未提交。")
        case .finalVerification(let reason):
            return [tr("服务器已接受最终文件，但未能确认其大小。"), reason, tr("请刷新目录后核对结果。")].compactMap { $0 }.joined()
        case .cleanup(let failure, let temporaryName):
            let reason = failure is CancellationError ? tr("上传已取消。") : failure.localizedDescription
            return tr("\(reason) 未能确认暂存文件已清理，可在当前云盘目录检查 \(temporaryName)。")
        }
    }
}

/// One extension can receive dozens of create callbacks simultaneously. Never block
/// a Swift worker thread while competing for an upload connection.
actor UploadSlots {
    static let shared = UploadSlots(limit: 2)
    private var free: Int
    private var queue: [(UUID, CheckedContinuation<Void, Error>)] = []
    init(limit: Int) { free = max(1, limit) }

    func withSlot<T>(_ operation: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        if free > 0 {
            free -= 1
        } else {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, Error>) in
                    queue.append((id, waiter))
                }
            } onCancel: { Task { await self.cancel(id) } }
        }
        defer {
            if queue.isEmpty { free += 1 }
            else { queue.removeFirst().1.resume() }
        }
        try Task.checkCancellation()
        return try await operation()
    }

    private func cancel(_ id: UUID) {
        if let i = queue.firstIndex(where: { $0.0 == id }) {
            queue.remove(at: i).1.resume(throwing: CancellationError())
        }
    }
}

enum ManagedUpload {
    static func stagingName(for attempt: UUID) -> String { ".kcloud-upload-\(attempt.uuidString.lowercased()).part" }

    static func cause(_ error: Error) -> Error {
        switch error {
        case ManagedUploadError.stage(_, let failure): return failure
        case ManagedUploadError.cleanup(let failure, _): return cause(failure)
        default: return error
        }
    }

    static func canRecover(_ error: Error) -> Bool {
        switch cause(error) {
        case DAVProbeError.http(408), DAVProbeError.http(425), DAVProbeError.http(429),
             DAVProbeError.http(500...599), ManagedUploadError.finalVerification, DAVFileError.pendingDelete:
            return true
        case DAVProbeError.network(let code):
            return [NSURLErrorTimedOut, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost,
                    NSURLErrorNetworkConnectionLost, NSURLErrorDNSLookupFailed, NSURLErrorNotConnectedToInternet,
                    NSURLErrorResourceUnavailable, NSURLErrorDataNotAllowed].contains(code)
        default:
            return false
        }
    }

    static func missingLocalFile(_ failure: Error) -> Bool {
        let error = failure as NSError
        switch error.domain {
        case NSCocoaErrorDomain: return [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code)
        case NSPOSIXErrorDomain: return error.code == Int(ENOENT)
        case NSURLErrorDomain: return error.code == NSURLErrorFileDoesNotExist
        default: return false
        }
    }

    @discardableResult
    static func send(file: URL, name: String, directory: URL, credentials: DAVAccessCredentials, attempt: UUID = UUID(),
                     beforeCommit: @Sendable () async throws -> Void = {},
                     checkpoint: (@Sendable (InterruptedUpload) async throws -> Void)? = nil,
                     progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> DAVEntry {
        try await sendRecorded(file: file, name: name, directory: directory, credentials: credentials, attempt: attempt,
                               beforeCommit: beforeCommit, checkpoint: checkpoint, progress: progress).entry
    }

    static func sendRecorded(file: URL, name: String, directory: URL, credentials: DAVAccessCredentials, attempt: UUID = UUID(),
                             beforeUpload: @Sendable () async throws -> Void = {},
                             beforeCommit: @Sendable () async throws -> Void = {},
                             checkpoint: (@Sendable (InterruptedUpload) async throws -> Void)? = nil,
                             progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> (entry: DAVEntry, proof: UploadFingerprint) {
        let original = try localMetadata(file)
        return try await UploadSlots.shared.withSlot {
            // Only a cleanly discarded, uncommitted PUT may be retried here.
            // The journal keeps its attempt identity. Each pass rechecks both paths.
            for pass in 0...1 {
                try Task.checkCancellation()
                guard try localMetadata(file) == original else { throw ManagedUploadError.changed }
                do {
                    return try await sendOnce(file: file, name: name, directory: directory, credentials: credentials,
                                              attempt: attempt, beforeUpload: beforeUpload, beforeCommit: beforeCommit,
                                              checkpoint: checkpoint, progress: progress)
                } catch let error as ManagedUploadError {
                    guard pass == 0, retryableStagingFailure(error) else { throw error }
                    try await Task.sleep(for: .milliseconds(900))
                }
            }
            throw ManagedUploadError.verification
        }
    }

    static func retryableStagingFailure(_ error: ManagedUploadError) -> Bool {
        switch error {
        case .stage(tr("发送文件数据"), .http(400)), .verification: return true
        default: return false
        }
    }

    private static func sendOnce(file: URL, name: String, directory: URL, credentials: DAVAccessCredentials, attempt: UUID = UUID(),
                             beforeUpload: @Sendable () async throws -> Void = {},
                             beforeCommit: @Sendable () async throws -> Void = {},
                             checkpoint: (@Sendable (InterruptedUpload) async throws -> Void)? = nil,
                             progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> (entry: DAVEntry, proof: UploadFingerprint) {
        let destination: URL
        do { destination = try DAVFiles.safeChildURL(endpoint: credentials.endpoint, directory: directory, name: name) }
        catch let error as Pan123WebDAV.NameError { throw ManagedUploadError.rename(error.localizedDescription) }
        func inspect(_ target: URL, stage: String) async throws -> DAVEntry? {
            do { return try await DAVFiles.metadata(at: target, credentials: credentials) }
            catch { throw diagnostic(error, at: stage) }
        }
        let original = try localMetadata(file)
        let expected = original.size
        guard try await inspect(destination, stage: tr("检查目标名称")) == nil else { throw DAVFileError.exists }
        let temporaryName = stagingName(for: attempt)
        let temporary = try DAVFiles.safeChildURL(endpoint: credentials.endpoint, directory: directory, name: temporaryName)
        guard try await inspect(temporary, stage: tr("检查暂存名称")) == nil else { throw ManagedUploadError.temporaryCollision }
        try Task.checkCancellation()
        var journal = InterruptedUpload(attempt: attempt, target: destination)
        try await checkpoint?(journal)

        try await beforeUpload()
        try Task.checkCancellation()

        // 123 may ignore If-None-Match on PUT. Only the random staging object receives the bytes.
        // The server commits the user's chosen name with a single non-overwriting MOVE.
        var stagingMayExist = true
        var stagedTag: String?
        var phase = tr("发送文件数据")
        do {
            progress(0, expected)
            let code = try await StreamedDAVUpload(total: expected, progress: progress).put(file, at: temporary, credentials: credentials)
            switch code {
            case 200, 201, 204: break
            case 412:
                stagingMayExist = false
                throw ManagedUploadError.temporaryCollision
            case 403: throw DAVFileError.denied
            case 405, 501: throw DAVFileError.unsupported("PUT")
            case 300..<400: throw DAVProbeError.redirect
            default: throw DAVProbeError.http(code)
            }

            phase = tr("核对暂存文件")
            let latest = try localMetadata(file)
            guard latest.size == expected, latest.modified == original.modified else { throw ManagedUploadError.changed }
            var observed: DAVEntry?
            for delay in [0, 350, 1000, 2000] {
                if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
                try Task.checkCancellation()
                observed = try await DAVFiles.metadata(at: temporary, credentials: credentials)
                if let observed, !observed.isDirectory, observed.size == expected { break }
            }
            guard let staged = observed, !staged.isDirectory, staged.size == expected else {
                throw ManagedUploadError.verification
            }
            stagedTag = staged.etag
            // Catch name conflicts early for servers such as 123 which report an unhelpful 500 from MOVE.
            phase = tr("复核目标名称")
            guard try await DAVFiles.metadata(at: destination, credentials: credentials) == nil else { throw DAVFileError.exists }
            phase = tr("记录云端确认依据")
            let proof = try await fingerprint(file)
            let current = try localMetadata(file)
            guard proof.bytes == expected, current == original else { throw ManagedUploadError.changed }
            journal.fingerprint = proof
            journal.stagingETag = stagedTag
            try await checkpoint?(journal)
            try Task.checkCancellation()
            try await beforeCommit()

            // Once the commit starts, finish it even if the user presses Cancel. A cancelled network
            // request at this point could hide a successful MOVE and encourage an accidental retry.
            phase = tr("提交云端文件名")
            try await Task.detached {
                do {
                    try await DAVFiles.moveWithoutReplacing(temporary, to: destination, credentials: credentials)
                } catch {
                    let moveError = error
                    if let _ = try? await DAVFiles.metadata(at: destination, credentials: credentials),
                       let _ = try? await DAVFiles.metadata(at: temporary, credentials: credentials) {
                        throw DAVFileError.exists
                    }
                    throw moveError
                }
            }.value
            stagingMayExist = false
            let verified: DAVEntry?
            do {
                verified = try await Task.detached {
                    try await DAVFiles.metadata(at: destination, credentials: credentials)
                }.value
            } catch { throw ManagedUploadError.finalVerification(error.localizedDescription) }
            guard let verified, !verified.isDirectory, verified.size == expected else { throw ManagedUploadError.finalVerification(nil) }
            progress(expected, expected)
            return (verified, proof)
        } catch {
            let originalError = diagnostic(error, at: phase)
            if stagingMayExist {
                let tag = stagedTag
                let cleaned = await Task.detached {
                    do {
                        guard let remaining = try await DAVFiles.metadata(at: temporary, credentials: credentials) else { return true }
                        guard !remaining.isDirectory, tag == nil || remaining.etag == tag else { return false }
                        try await DAVFiles.delete(endpoint: credentials.endpoint, username: credentials.username,
                                                  password: credentials.password, entry: remaining)
                        return true
                    } catch { return false }
                }.value
                if !cleaned {
                    throw ManagedUploadError.cleanup(originalError, temporaryName)
                }
            }
            throw originalError
        }
    }

    /// Recheck the requested name before sending any more bytes. Another client
    /// may have created a different file of the same length at that name.
    static func recover(_ journal: InterruptedUpload, at destination: URL,
                        credentials: DAVAccessCredentials) async throws -> DAVEntry? {
        try DAVFiles.validateTarget(destination, under: credentials.endpoint)
        guard journal.target == destination else { throw DAVFileError.invalidPath }
        if let remote = try await DAVFiles.metadata(at: destination, credentials: credentials, timeout: 18) {
            guard let proof = journal.fingerprint, try await matches(remote, proof: proof, credentials: credentials) else {
                throw DAVFileError.exists
            }
            try? await discardStaging(journal, credentials: credentials)
            return remote
        }
        try await discardStaging(journal, credentials: credentials)
        return nil
    }

    static func discardStaging(_ journal: InterruptedUpload, credentials: DAVAccessCredentials) async throws {
        guard let tag = journal.stagingETag, DAVFiles.isStrongETag(tag) else { return }
        let staging = try DAVFiles.safeChildURL(endpoint: credentials.endpoint,
            directory: journal.target.deletingLastPathComponent(), name: stagingName(for: journal.attempt))
        guard let entry = try await DAVFiles.metadata(at: staging, credentials: credentials, timeout: 18),
              !entry.isDirectory, entry.etag == tag else { return }
        do {
            try await DAVFiles.delete(endpoint: credentials.endpoint, username: credentials.username,
                                      password: credentials.password, entry: entry)
        } catch DAVFileError.stale {
            // A replacement after PROPFIND failed the If-Match check. The new upload uses a fresh name.
        }
    }

    static func matches(_ remote: DAVEntry, proof: UploadFingerprint, credentials: DAVAccessCredentials) async throws -> Bool {
        guard !remote.isDirectory, remote.size == proof.bytes else { return false }
        return try await readback(remote, credentials: credentials) == proof
    }

    static func readback(_ remote: DAVEntry, credentials: DAVAccessCredentials,
                         progress: @escaping @Sendable (Int64, Int64?) -> Void = { _, _ in }) async throws -> UploadFingerprint {
        guard !remote.isDirectory else { throw FileCacheError.notFile }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try await LocalCacheDownload.fetch(remote, credentials: credentials, to: temporary, kind: .verification, progress: progress)
        let proof = try await fingerprint(temporary)
        let final = try await DAVFiles.metadata(at: remote.url, credentials: credentials, timeout: 18)
        guard let final, final.size == remote.size, final.etag == remote.etag,
              final.modifiedAt == remote.modifiedAt, !final.isDirectory else { throw DAVFileError.stale }
        return proof
    }

    static func fingerprint(_ file: URL) async throws -> UploadFingerprint {
        let reader: FileHandle
        do { reader = try FileHandle(forReadingFrom: file) }
        catch {
            if missingLocalFile(error) { throw ManagedUploadError.sourceRemoved }
            throw error
        }
        defer { try? reader.close() }
        return try fingerprint(reader)
    }

    static func fingerprint(_ reader: FileHandle) throws -> UploadFingerprint {
        var hash = SHA256()
        var bytes: Int64 = 0
        while let buffer = try reader.read(upToCount: 1024 * 1024), !buffer.isEmpty {
            try Task.checkCancellation()
            bytes += Int64(buffer.count)
            hash.update(data: buffer)
        }
        try Task.checkCancellation()
        return UploadFingerprint(bytes: bytes, sha256: Data(hash.finalize()))
    }

    private static func diagnostic(_ error: Error, at stage: String) -> Error {
        guard let failure = error as? DAVProbeError else { return error }
        switch failure {
        case .http, .network: return ManagedUploadError.stage(stage, failure)
        default: return error
        }
    }

    private static func localMetadata(_ file: URL) throws -> (size: Int64, modified: Date?) {
        var source = file
        source.removeAllCachedResourceValues()
        guard source.isFileURL else { throw ManagedUploadError.localFile }
        let value: URLResourceValues
        do { value = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]) }
        catch {
            if missingLocalFile(error) { throw ManagedUploadError.sourceRemoved }
            throw ManagedUploadError.localFile
        }
        guard value.isRegularFile == true, let size = value.fileSize, size >= 0 else { throw ManagedUploadError.localFile }
        return (Int64(size), value.contentModificationDate)
    }
}

/// A foreground URLSession streams the file while the app runs. Only progress and the HTTP status are retained.
private final class StreamedDAVUpload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let total: Int64
    private let progress: @Sendable (Int64, Int64) -> Void
    private let lock = NSLock()
    private let pacer = TransferPacer(upload: true)
    private var task: URLSessionUploadTask?
    private var continuation: CheckedContinuation<Int, Error>?
    private var cancelled = false

    init(total: Int64, progress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.total = total
        self.progress = progress
    }

    func put(_ file: URL, at target: URL, credentials: DAVAccessCredentials) async throws -> Int {
        try DAVFiles.validateTarget(target, under: credentials.endpoint)
        guard !credentials.username.isEmpty, !credentials.username.contains(":"), !credentials.password.isEmpty else {
            throw DAVProbeError.invalidCredentials
        }
        let auth = Data("\(credentials.username):\(credentials.password)".utf8).base64EncodedString()
        var request = URLRequest(url: target)
        request.httpMethod = "PUT"
        request.setValue("Basic " + auth, forHTTPHeaderField: "Authorization")
        request.setValue("*", forHTTPHeaderField: "If-None-Match")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(String(total), forHTTPHeaderField: "Content-Length")
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = 90
        config.timeoutIntervalForResource = 7 * 24 * 60 * 60
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let upload = session.uploadTask(with: request, fromFile: file)
        defer { TrafficMeter.record(upload.countOfBytesSent, kind: .upload, account: credentials.connectionID) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { result in
                lock.lock()
                continuation = result
                task = upload
                let stop = cancelled
                lock.unlock()
                if stop { upload.cancel() } else { upload.resume() }
            }
        } onCancel: {
            self.lock.lock()
            self.cancelled = true
            let current = self.task
            self.lock.unlock()
            current?.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Never replay a staging write at a redirect target.
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        pacer.observe(task, bytes: totalBytesSent)
        progress(min(max(0, totalBytesSent), total), total)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let result = continuation
        continuation = nil
        self.task = nil
        let stopped = cancelled
        lock.unlock()
        if stopped { result?.resume(throwing: CancellationError()) }
        else if let error {
            if ManagedUpload.missingLocalFile(error) { result?.resume(throwing: ManagedUploadError.sourceRemoved) }
            else { result?.resume(throwing: DAVProbeError.network((error as NSError).code)) }
        }
        else if let response = task.response as? HTTPURLResponse { result?.resume(returning: response.statusCode) }
        else { result?.resume(throwing: DAVFileError.malformed) }
    }
}

/// Connects the upload receipt, cloud readback and the local copy to one version.
struct UploadReleaseVerification: Sendable {
    let remote: URL
    let credentials: DAVAccessCredentials
    let receipt: UploadConfirmation
    let fingerprint: UploadFingerprint

    init(remote: URL, credentials: DAVAccessCredentials, receipt: UploadConfirmation?, fingerprint: UploadFingerprint?) throws {
        guard let receipt, let fingerprint, fingerprint.sha256.count == 32, fingerprint.bytes == receipt.bytes else {
            throw UploadReleaseError.noBaseline
        }
        self.remote = remote
        self.credentials = credentials
        self.receipt = receipt
        self.fingerprint = fingerprint
    }

    func matchesVersion(_ entry: DAVEntry) -> Bool {
        guard !entry.isDirectory, entry.url == remote, entry.size == receipt.bytes,
              receipt.etag?.isEmpty == false || receipt.modifiedAt != nil else { return false }
        if let tag = receipt.etag, !tag.isEmpty {
            guard let current = entry.etag else { return false }
            func normalized(_ value: String) -> String { value.hasPrefix("W/") ? String(value.dropFirst(2)) : value }
            guard normalized(tag) == normalized(current) else { return false }
        }
        return receipt.modifiedAt == nil || receipt.modifiedAt == entry.modifiedAt
    }

    func currentVersion() async throws -> DAVEntry {
        try Task.checkCancellation()
        guard let entry = try await DAVFiles.metadata(at: remote, credentials: credentials, timeout: 18),
              matchesVersion(entry) else { throw UploadReleaseError.versionChanged }
        return entry
    }

    func verifyCloud() async throws {
        let entry = try await currentVersion()
        guard try await ManagedUpload.readback(entry, credentials: credentials) == fingerprint else {
            throw UploadReleaseError.cloudMismatch
        }
        try Task.checkCancellation()
    }
}

enum UploadReleaseError: LocalizedError {
    case noBaseline, versionChanged, localMismatch, cloudMismatch, pending
    var errorDescription: String? {
        switch self {
        case .noBaseline: return tr("缺少本次上传的 SHA-256 指纹，已保留副本。")
        case .versionChanged: return tr("文件版本已变化或缺少版本记录，已保留副本。")
        case .localMismatch: return tr("本机副本与上传原件不同，已保留副本。")
        case .cloudMismatch: return tr("云端 SHA-256 与上传原件不同，已保留副本。")
        case .pending: return tr("存在待同步操作或无法确认同步状态，已保留副本。")
        }
    }
}
