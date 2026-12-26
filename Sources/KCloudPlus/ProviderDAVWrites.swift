import CryptoKit
import Foundation

enum ProviderWriteError: LocalizedError {
    case versionChanged, missingValidation, directoryNotEmpty, incompleteDirectory, readOnly, missingContents, fileType, contentMismatch
    case recovery(String, String)
    case cleanup(String)
    var errorDescription: String? {
        switch self {
        case .versionChanged: return tr("云端项目已有更新，本地更改已保留。请核对最新版本后重试。")
        case .missingValidation: return tr("云端未提供可用于安全替换的版本信息，本地更改已保留。")
        case .readOnly: return tr("此连接当前为只读。")
        case .directoryNotEmpty: return tr("文件夹内仍有项目。")
        case .incompleteDirectory: return tr("无法完整读取文件夹内容，已停止操作。请检查子项权限并刷新目录后再试。")
        case .contentMismatch: return tr("云端内容未通过 SHA-256 校验。本机原件已保留，请核对云端文件。")
        case .missingContents: return tr("当前没有可上传的文件内容。")
        case .fileType: return tr("此云盘支持普通文件和文件夹。")
        case .recovery(let name, let detail): return tr("未能确认操作完成。原件可能保存在同目录的“\(name)”，请核对后恢复。\(detail)")
        case .cleanup(let name): return tr("新版已提交，旧版本备份“\(name)”仍在原目录。")
        }
    }
}

/// A provider may ignore PUT conditions and return successful locks it doesn't enforce.
/// Moving an original aside with Overwrite:F preserves the exact bytes present at commit time.
enum ProviderDAVWrites {
    static func sameVersion(_ a: DAVEntry, _ b: DAVEntry) -> Bool {
        guard a.isDirectory == b.isDirectory, a.size == b.size else { return false }
        if let x = a.etag, !x.isEmpty, let y = b.etag, !y.isEmpty {
            if x == y { return true }
            // Apache can promote a recently written W/"..." to "..." after its timestamp ages.
            // HTTP mutations still use only real strong If-Match tags, and parked bytes are verified.
            let first = x.hasPrefix("W/") ? String(x.dropFirst(2)) : x
            let second = y.hasPrefix("W/") ? String(y.dropFirst(2)) : y
            return first == second && a.modifiedAt != nil && a.modifiedAt == b.modifiedAt
        }
        if let x = a.modifiedAt, let y = b.modifiedAt { return x == y }
        return a.isDirectory && a.createdAt != nil && a.createdAt == b.createdAt
    }

    /// 123 assigns a new creation date, modification date and ETag even to a pure rename.
    /// Keep an independent fingerprint before we move an original into a recovery slot.
    static func fingerprint(_ entry: DAVEntry, _ c: DAVAccessCredentials,
                            progress: @escaping @Sendable (Int64, Int64?) -> Void = { _, _ in }) async throws -> Data {
        if entry.isDirectory {
            let children = try await childrenForMutation(entry, c)
            struct Child: Codable {
                let name: String
                let folder: Bool
                let size: Int64?
                let tag: String?
                let modified: Date?
            }
            let rows = children.sorted { $0.name < $1.name }.map {
                Child(name: $0.name, folder: $0.isDirectory, size: $0.size, tag: $0.etag, modified: $0.modifiedAt)
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return Data(SHA256.hash(data: try encoder.encode(rows)))
        }
        return try await DAVFingerprint.read(entry, credentials: c, progress: progress)
    }

    static func childrenForMutation(_ entry: DAVEntry, _ c: DAVAccessCredentials) async throws -> [DAVEntry] {
        do {
            return try await DAVFiles.list(endpoint: c.endpoint, username: c.username, password: c.password,
                                           directory: entry.url, requireComplete: true)
        } catch {
            // A child-specific 404 must not be mapped to Finder's noSuchItem for its parent.
            switch error {
            case DAVProbeError.http(403), DAVProbeError.http(404), DAVProbeError.http(410), DAVFileError.malformed:
                throw ProviderWriteError.incompleteDirectory
            default: throw error
            }
        }
    }

    /// A deterministic name makes a replay after an extension restart idempotent. Check the bytes
    /// if it already exists, since another app could have written a similarly named document.
    static func saveConflict(file: URL, preferred: String, parent: URL, c: DAVAccessCredentials,
                             verifyContents: Bool = false,
                             record: (DAVEntry, UploadFingerprint) throws -> Void = { _, _ in },
                             beforeCommit: @Sendable () throws -> Void = {},
                             progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> DAVEntry {
        let proof = try await ManagedUpload.fingerprint(file)
        let bytes = proof.sha256
        let suffix = "（冲突副本-" + bytes.prefix(7).map { String(format: "%02x", $0) }.joined() + "）"
        let ext = (preferred as NSString).pathExtension
        let ending = ext.isEmpty ? "" : "." + String(ext.prefix(20))
        var stem = (preferred as NSString).deletingPathExtension
        while (stem + suffix + ending).utf8.count > 245 && !stem.isEmpty { stem.removeLast() }
        let name = stem + suffix + ending
        let path = try DAVFiles.safeChildURL(endpoint: c.endpoint, directory: parent, name: name)
        let saved: (entry: DAVEntry, proof: UploadFingerprint)
        do { saved = try await ManagedUpload.sendRecorded(file: file, name: name, directory: parent, credentials: c, beforeCommit: beforeCommit, progress: progress) }
        catch DAVFileError.exists {
            let prior = try await require(path, c)
            guard !prior.isDirectory, try await fingerprint(prior, c) == bytes else { throw DAVFileError.exists }
            try beforeCommit()
            saved = (prior, proof)
        }
        if verifyContents {
            guard try await ManagedUpload.matches(saved.entry, proof: saved.proof, credentials: c) else {
                throw ProviderWriteError.contentMismatch
            }
        }
        try record(saved.entry, saved.proof)
        return saved.entry
    }

    static func require(_ url: URL, _ c: DAVAccessCredentials) async throws -> DAVEntry {
        guard let e = try await DAVFiles.metadata(at: url, credentials: c) else { throw DAVProbeError.http(404) }
        return e
    }

    private static func checkOriginal(_ source: DAVEntry, _ c: DAVAccessCredentials) async throws {
        guard sameVersion(source, source) else { throw ProviderWriteError.missingValidation }
        guard try await sameVersion(source, require(source.url, c)) else { throw ProviderWriteError.versionChanged }
    }

    static func rename(_ source: DAVEntry, to destination: URL, _ c: DAVAccessCredentials) async throws -> DAVEntry {
        try await checkOriginal(source, c)
        guard try await DAVFiles.metadata(at: destination, credentials: c) == nil else { throw DAVFileError.exists }
        try Task.checkCancellation()
        return try await Task.detached {
            try await DAVFiles.move(source, to: destination, credentials: c)
            let moved = try await require(destination, c)
            guard moved.isDirectory == source.isDirectory, moved.size == source.size else { throw ProviderWriteError.versionChanged }
            return moved
        }.value
    }

    private static func parkedName() -> String { "MochiMount-Recovery-" + UUID().uuidString.lowercased() }
    private static func verifiedFingerprint(_ original: DAVEntry, _ c: DAVAccessCredentials) async throws -> Data {
        let baseline = try await fingerprint(original, c)
        try await checkOriginal(original, c)
        return baseline
    }

    private static func park(_ original: DAVEntry, at slot: URL, baseline: Data, verifyParkedBytes: Bool = false, _ c: DAVAccessCredentials) async throws -> DAVEntry {
        do { try await DAVFiles.move(original, to: slot, credentials: c) }
        catch {
            // A timeout may mask a successful MOVE. Restoration never overwrites a concurrent writer.
            if let parked = try? await require(slot, c) {
                try await restore(parked, original.url, c, failure: error)
            }
            throw error
        }
        let parked: DAVEntry
        do { parked = try await require(slot, c) }
        catch { throw ProviderWriteError.recovery(slot.lastPathComponent, error.localizedDescription) }
        do {
            guard parked.isDirectory == original.isDirectory, parked.size == original.size else { throw ProviderWriteError.versionChanged }
            // Even conventional DAV backends may change ETag when renaming. An unchanged strong
            // validator is a shortcut. A changed validator needs an independent comparison.
            if verifyParkedBytes || original.isDirectory || Pan123WebDAV.recognizes(c.endpoint) || !sameVersion(original, parked) || original.etag == nil || original.etag != parked.etag || original.etag?.hasPrefix("W/") == true {
                guard try await fingerprint(parked, c) == baseline else { throw ProviderWriteError.versionChanged }
            }
        } catch { try await restore(parked, original.url, c, failure: error) }
        return parked
    }

    private static func restore(_ parked: DAVEntry, _ original: URL, _ c: DAVAccessCredentials, failure: Error) async throws -> Never {
        do { try await DAVFiles.move(parked, to: original, credentials: c) }
        catch { throw ProviderWriteError.recovery(parked.name, failure.localizedDescription) }
        throw failure
    }

    static func replace(_ original: DAVEntry, to destination: URL, contents: URL, _ c: DAVAccessCredentials,
                        reviewedFingerprint: UploadFingerprint? = nil, verifyContents: Bool = false,
                        archivePrevious: @escaping @Sendable (DAVEntry, Data) async throws -> Bool = { _, _ in false },
                        record: (DAVEntry, UploadFingerprint) throws -> Void = { _, _ in },
                        recovery: @escaping @Sendable (String) -> Void = { _ in },
                        beforeUpload: @escaping @Sendable () async throws -> Void = {},
                        beforeCommit: @escaping @Sendable () async throws -> Void = {},
                        warning: @escaping @Sendable (String) async -> Void,
                        progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> DAVEntry {
        guard !original.isDirectory else { throw ProviderWriteError.fileType }
        let dir = destination.deletingLastPathComponent()
        let upload = ".kcloud-edit-" + UUID().uuidString.lowercased() + ".part"
        let slot = try DAVFiles.safeChildURL(endpoint: c.endpoint, directory: original.url.deletingLastPathComponent(), name: parkedName())
        try await checkOriginal(original, c)
        let uploaded = try await ManagedUpload.sendRecorded(file: contents, name: upload, directory: dir, credentials: c,
                                                          beforeUpload: beforeUpload, beforeCommit: beforeUpload, progress: progress)
        let staged = uploaded.entry
        let committed: DAVEntry
        do {
            let baseline = try await verifiedFingerprint(original, c)
            if let reviewedFingerprint, baseline != reviewedFingerprint.sha256 {
                throw ProviderWriteError.versionChanged
            }
            try Task.checkCancellation()
            try await beforeCommit()
            committed = try await Task.detached {
                let journal = try ProviderRecovery(original.url, backup: slot, to: destination, deleting: false, credentials: c, backupSHA256: baseline)
                defer { withExtendedLifetime(journal) {} }
                recovery(tr("若同步中断，原目录内的“") + slot.lastPathComponent + tr("”是本次操作的备份名。"))
                // A replacement can discard the only intact cloud copy. Always verify both
                // sides, even for a folder that does not request hashes for new uploads.
                let parked = try await park(original, at: slot, baseline: baseline, verifyParkedBytes: true, c)
                do { try await DAVFiles.move(staged, to: destination, credentials: c) }
                catch { try await restore(parked, original.url, c, failure: error) }
                var new: DAVEntry
                do { new = try await require(destination, c) }
                catch { throw ProviderWriteError.recovery(parked.name, error.localizedDescription) }
                guard !new.isDirectory, new.size == staged.size else {
                    throw ProviderWriteError.recovery(parked.name, tr("云端未确认新文件字节数。"))
                }
                do {
                    let digest = try await fingerprint(new, c)
                    let after = try await require(destination, c)
                    guard acceptsReadback(new, after: after, digest: digest, proof: uploaded.proof) else {
                        throw ProviderWriteError.versionChanged
                    }
                    new = after
                } catch { throw ProviderWriteError.recovery(parked.name, tr("新版内容未通过核对，已保留备份。")) }
                // Do not turn a successful edit into an automatic retry if old-version cleanup fails.
                do {
                    // The callback only claims an older version after the replacement is durable.
                    // An ambiguous version MOVE must never fall through to permanent cleanup.
                    if try await !archivePrevious(parked, baseline) { try await removeUnchanged(parked, c) }
                    journal.resolved()
                } catch {
                    await warning(tr("新版已提交，旧版归档未确认。请核对最近删除或原目录的“") + parked.name + tr("”。") + error.localizedDescription)
                }
                return new
            }.value
        } catch {
            await Task.detached { try? await removeUnchanged(staged, c) }.value
            throw error
        }
        try record(committed, uploaded.proof)
        return committed
    }

    /// An Apache DAV validator may strengthen as its timestamp ages. Accept that one-way
    /// transition only alongside an exact SHA-256 match and an unchanged non-nil modification date.
    static func acceptsReadback(_ before: DAVEntry, after: DAVEntry, digest: Data, proof: UploadFingerprint) -> Bool {
        guard before.url == after.url, !before.isDirectory, !after.isDirectory, digest == proof.sha256,
              digest.count == 32, before.size == proof.bytes, after.size == proof.bytes,
              before.modifiedAt == after.modifiedAt else { return false }
        if before.etag == after.etag { return true }
        guard let tag = DAVContentRequest.strongTag(after.etag), before.modifiedAt != nil else { return false }
        return before.etag == "W/" + tag
    }

    private static func removeUnchanged(_ entry: DAVEntry, _ c: DAVAccessCredentials,
                                        requireEmpty: Bool = false, beforeDelete: () throws -> Void = {}) async throws {
        guard let now = try await DAVFiles.metadata(at: entry.url, credentials: c) else { return }
        guard sameVersion(now, entry) else { throw ProviderWriteError.versionChanged }
        if requireEmpty, !(try await childrenForMutation(now, c)).isEmpty { throw ProviderWriteError.directoryNotEmpty }
        try beforeDelete()
        try await DAVFiles.delete(endpoint: c.endpoint, username: c.username, password: c.password, entry: now)
    }

    static func delete(_ original: DAVEntry, recursive: Bool, _ c: DAVAccessCredentials,
                       validateParked: @escaping @Sendable (DAVEntry) async throws -> Void = { _ in },
                       beforeCommit: @escaping @Sendable () throws -> Void = {},
                       recovery: @escaping @Sendable (String) -> Void = { _ in }) async throws {
        // Directory DELETE is recursive on WebDAV, including if another device created a child.
        // Park first, then inspect the uniquely named original before authorizing that DELETE.
        let slot = try DAVFiles.safeChildURL(endpoint: c.endpoint, directory: original.url.deletingLastPathComponent(), name: parkedName())
        if original.isDirectory, !recursive {
            let existing = try await childrenForMutation(original, c)
            guard existing.isEmpty else { throw ProviderWriteError.directoryNotEmpty }
        }
        let baseline = try await verifiedFingerprint(original, c)
        try Task.checkCancellation()
        try beforeCommit()
        try await Task.detached {
            let journal = try ProviderRecovery(original.url, backup: slot, to: nil, deleting: true, credentials: c, backupSHA256: baseline)
            defer { withExtendedLifetime(journal) {} }
            recovery(tr("若删除中断，请在原目录检查“") + slot.lastPathComponent + tr("”。"))
            let parked = try await park(original, at: slot, baseline: baseline, c)
            do {
                try await validateParked(parked)
                try await removeUnchanged(parked, c, requireEmpty: parked.isDirectory && !recursive,
                                          beforeDelete: {
                                              try beforeCommit()
                                              try journal.armDeletion()
                                          })
                journal.resolved()
            } catch DAVFileError.pendingDelete {
                // DELETE might have committed. Repeating it or moving the pending object is unsafe.
                throw ProviderWriteError.recovery(parked.name, DAVFileError.pendingDelete.localizedDescription)
            } catch { try await restore(parked, original.url, c, failure: error) }
        }.value
    }
}

/// Hash each response chunk on the session's serial delegate queue. No temporary file, URL cache
/// or concatenated response body is required, even if the file exceeds local free space.
private final class DAVFingerprint: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let endpoint: URL
    private let auth: String
    private let account: String
    private let remote: DAVEntry
    private let progress: @Sendable (Int64, Int64?) -> Void
    private var resolver: CheckedContinuation<Data, Error>?
    private var redirects = DAVContentRequest()
    private var hasher = SHA256()
    private var received: Int64 = 0
    private var expected: Int64?
    private var failure: Error?
    private var nextReport: TimeInterval = 0

    private init(_ entry: DAVEntry, credentials c: DAVAccessCredentials,
                 progress: @escaping @Sendable (Int64, Int64?) -> Void) {
        endpoint = c.endpoint
        auth = "Basic " + Data("\(c.username):\(c.password)".utf8).base64EncodedString()
        account = c.connectionID
        remote = entry
        self.progress = progress
    }

    static func read(_ entry: DAVEntry, credentials c: DAVAccessCredentials,
                     progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> Data {
        try DAVFiles.validateTarget(entry.url, under: c.endpoint)
        guard !c.username.isEmpty, !c.username.contains(":"), !c.password.isEmpty else { throw DAVProbeError.invalidCredentials }
        let delegate = DAVFingerprint(entry, credentials: c, progress: progress)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 90
        configuration.timeoutIntervalForResource = 7 * 24 * 3600
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let request = DAVContentRequest.get(entry.url, authorization: delegate.auth, etag: entry.etag)
        let dataTask = session.dataTask(with: request)
        let hash = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                delegate.start(dataTask, continuation: continuation)
            }
        } onCancel: { delegate.cancel() }
        try Task.checkCancellation()
        return hash
    }

    // A cancellation before resume() must not race a delegate completing without its continuation.
    private let lock = NSLock()
    private var stopped = false
    private var active: URLSessionDataTask?
    private func start(_ task: URLSessionDataTask, continuation: CheckedContinuation<Data, Error>) {
        lock.withLock {
            guard !stopped else { continuation.resume(throwing: CancellationError()); return }
            active = task
            resolver = continuation
            task.resume()
        }
    }

    private func cancel() {
        let task = lock.withLock { stopped = true; return active }
        task?.cancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest proposed: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = proposed.url, let authenticated = redirects.follow(url, under: endpoint) else {
            completionHandler(nil)
            return
        }
        completionHandler(DAVContentRequest.get(url, authorization: authenticated ? auth : nil, etag: remote.etag))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            failure = DAVFileError.malformed
            completionHandler(.cancel)
            return
        }
        switch http.statusCode {
        case 200:
            let length = response.expectedContentLength
            if let size = remote.size, length >= 0, length != size { failure = FileCacheError.wrongLength }
            expected = remote.size ?? (length >= 0 ? length : nil)
        case 300..<400: failure = DAVProbeError.redirect
        case 412: failure = FileCacheError.remoteChanged
        default: failure = DAVProbeError.http(http.statusCode)
        }
        completionHandler(failure == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let (sum, overflow) = received.addingReportingOverflow(Int64(data.count))
        guard !overflow, sum <= (expected ?? Int64.max) else {
            failure = FileCacheError.wrongLength
            dataTask.cancel()
            return
        }
        hasher.update(data: data)
        received = sum
        let now = ProcessInfo.processInfo.systemUptime
        if now >= nextReport {
            progress(received, expected)
            nextReport = now + 0.5
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let continuation = lock.withLock {
            defer { active = nil; resolver = nil }
            return resolver
        }
        guard let continuation else { return }
        TrafficMeter.record(received, kind: .verification, account: account)
        if let failure { continuation.resume(throwing: failure) }
        else if let error {
            if (error as? URLError)?.code == .cancelled { continuation.resume(throwing: CancellationError()) }
            else { continuation.resume(throwing: DAVProbeError.network((error as NSError).code)) }
        } else if (task.response as? HTTPURLResponse)?.statusCode != 200 || received != (expected ?? received) {
            continuation.resume(throwing: FileCacheError.wrongLength)
        } else {
            progress(received, received)
            continuation.resume(returning: Data(hasher.finalize()))
        }
    }
}
