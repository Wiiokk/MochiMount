import Foundation

enum ManagedUploadError: LocalizedError {
    case localFile
    case sourceRemoved
    case stage(String, String)
    case rename(String)
    case changed
    case temporaryCollision
    case verification
    case finalVerification(String?)
    case cleanup(String, String)

    var errorDescription: String? {
        switch self {
        case .stage(let name, let message): return "在“\(name)”阶段，\(message)"
        case .rename(let reason): return "\(reason) 可在传输中心选择“更名后重试…”，本地文件名会保留。"
        case .localFile: return "无法读取选中的本地文件。"
        case .sourceRemoved: return "源文件已移走或移除，本次上传已停止。"
        case .changed: return "上传期间本地文件发生了变化，请重新选择文件。"
        case .temporaryCollision: return "远端暂存名称发生冲突，请重新上传。"
        case .verification: return "服务器报告的暂存文件大小与本地不符或未提供大小，本次上传未提交。"
        case .finalVerification(let reason):
            return ["服务器已接受最终文件，但未能确认其大小。", reason, "请刷新目录后核对结果。"].compactMap { $0 }.joined()
        case .cleanup(let reason, let temporaryName):
            return "\(reason) 未能确认暂存文件已清理，可在当前云盘目录检查 \(temporaryName)。"
        }
    }
}

enum ManagedUpload {
    static func stagingName(for attempt: UUID) -> String { ".kcloud-upload-\(attempt.uuidString.lowercased()).part" }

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
                     beforeCommit: @Sendable () throws -> Void = {},
                     progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> DAVEntry {
        let destination: URL
        do { destination = try DAVFiles.safeChildURL(endpoint: credentials.endpoint, directory: directory, name: name) }
        catch let error as Pan123WebDAV.NameError { throw ManagedUploadError.rename(error.localizedDescription) }
        func inspect(_ target: URL, stage: String) async throws -> DAVEntry? {
            do { return try await DAVFiles.metadata(at: target, credentials: credentials) }
            catch { throw diagnostic(error, at: stage) }
        }
        let original = try localMetadata(file)
        let expected = original.size
        guard try await inspect(destination, stage: "检查目标名称") == nil else { throw DAVFileError.exists }
        let temporaryName = stagingName(for: attempt)
        let temporary = try DAVFiles.safeChildURL(endpoint: credentials.endpoint, directory: directory, name: temporaryName)
        guard try await inspect(temporary, stage: "检查暂存名称") == nil else { throw ManagedUploadError.temporaryCollision }
        try Task.checkCancellation()

        // 123 may ignore If-None-Match on PUT. Only the random staging object receives the bytes.
        // The server commits the user's chosen name with a single non-overwriting MOVE.
        var stagingMayExist = true
        var stagedTag: String?
        var phase = "发送文件数据"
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

            phase = "核对暂存文件"
            let latest = try localMetadata(file)
            guard latest.size == expected, latest.modified == original.modified else { throw ManagedUploadError.changed }
            guard let staged = try await DAVFiles.metadata(at: temporary, credentials: credentials),
                  !staged.isDirectory, staged.size == expected else { throw ManagedUploadError.verification }
            stagedTag = staged.etag
            // Catch name conflicts early for servers such as 123 which report an unhelpful 500 from MOVE.
            phase = "复核目标名称"
            guard try await DAVFiles.metadata(at: destination, credentials: credentials) == nil else { throw DAVFileError.exists }
            try Task.checkCancellation()
            try beforeCommit()

            // Once the commit starts, finish it even if the user presses Cancel. A cancelled network
            // request at this point could hide a successful MOVE and encourage an accidental retry.
            phase = "提交云端文件名"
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
            return verified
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
                    let reason = originalError is CancellationError ? "上传已取消。" : originalError.localizedDescription
                    throw ManagedUploadError.cleanup(reason, temporaryName)
                }
            }
            throw originalError
        }
    }

    private static func diagnostic(_ error: Error, at stage: String) -> Error {
        guard let failure = error as? DAVProbeError else { return error }
        switch failure {
        case .http, .network: return ManagedUploadError.stage(stage, failure.localizedDescription)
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
