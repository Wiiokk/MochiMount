import CryptoKit
import Darwin
import Foundation

struct LocalCacheStatus: Identifiable, Sendable, Equatable {
    let entry: DAVEntry
    let url: URL
    let isPinned: Bool
    let byteCount: Int64
    let lastAccess: Date
    let validatedAt: Date
    let expiresAt: Date?
    var id: URL { entry.url }
}

actor LocalFileCache {
    static let shared = LocalFileCache()
    static let lifetime: TimeInterval = 24 * 60 * 60

    private let root: URL
    private let clock: @Sendable () -> Date
    private let availableSpace: @Sendable (URL) -> Int64?
    private let fm = FileManager.default

    init(root: URL? = nil, clock: @escaping @Sendable () -> Date = { Date() },
         availableSpace: @escaping @Sendable (URL) -> Int64? = { CacheDiskPressure.available(at: $0) }) {
        self.availableSpace = availableSpace
        self.root = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("KCloud+/FileCache-v1", isDirectory: true)
        self.clock = clock
    }

    private struct Identity: Codable, Equatable {
        let inode: UInt64
        let size: Int64
        let modificationSeconds: Int
        let modificationNanos: Int
        let changeSeconds: Int
        let changeNanos: Int

        init(_ stat: stat) {
            inode = UInt64(stat.st_ino)
            size = stat.st_size
            modificationSeconds = stat.st_mtimespec.tv_sec
            modificationNanos = stat.st_mtimespec.tv_nsec
            changeSeconds = stat.st_ctimespec.tv_sec
            changeNanos = stat.st_ctimespec.tv_nsec
        }
    }

    private struct Record: Codable {
        var entry: DAVEntry
        let generation: UUID
        let localName: String
        let digest: String
        let file: Identity
        var pinned: Bool
        var accessed: Date
        var validated: Date
    }

    func obtain(_ entry: DAVEntry, credentials: DAVAccessCredentials, pin: Bool = false, transferID: UUID? = nil,
                willDownload: (@Sendable (Int64?) async -> Void)? = nil,
                progress: @escaping @Sendable (Int64, Int64?) -> Void = { _, _ in }) async throws -> URL {
        let directory = try location(entry.url, credentials)
        guard !entry.isDirectory else { throw FileCacheError.notFile }
        try createStorage(directory)
        let lock = try await lockDirectory(directory)
        defer { release(lock) }
        cleanInterruptedDownloads(directory)
        var previous = try active(directory)
        let metadata: DAVEntry?
        do { metadata = try await DAVFiles.metadata(at: entry.url, credentials: credentials) }
        catch {
            if offline(error), var copy = previous {
                copy.accessed = clock()
                copy.pinned = pin || copy.pinned
                try save(copy, directory)
                return path(copy, directory)
            }
            throw error
        }
        guard let current = metadata else { throw DAVProbeError.http(404) }
        guard !current.isDirectory else { throw FileCacheError.notFile }
        if var existing = previous {
            let local = path(existing, directory)
            guard try await unchanged(existing, at: local) else { throw FileCacheError.locallyEdited }
            if sameVersion(existing.entry, current) {
                existing.accessed = clock()
                existing.validated = clock()
                existing.pinned = existing.pinned || pin
                existing.entry = current
                try save(existing, directory)
                progress(existing.file.size, existing.file.size)
                return local
            }
            previous = existing
        }

        let generation = UUID()
        let temporary = directory.appendingPathComponent("incoming-" + generation.uuidString)
        defer { _ = Darwin.unlink(temporary.path) }
        await willDownload?(current.size)
        try Task.checkCancellation()
        if let transferID {
            try await ResumableDownload.fetch(current, credentials: credentials,
                                              checkpoint: DownloadCheckpoint(directory: directory, transfer: transferID),
                                              to: temporary, progress: progress)
        } else {
            try await LocalCacheDownload.fetch(current, credentials: credentials, to: temporary, progress: progress)
        }
        guard chmod(temporary.path, 0o400) == 0 else { throw FileCacheError.unavailable }
        let digest = try await hashFile(temporary)
        guard let confirmed = try await DAVFiles.metadata(at: entry.url, credentials: credentials),
              !confirmed.isDirectory, consistent(current, confirmed),
              transferID == nil || current.etag == nil || current.etag == confirmed.etag else { throw FileCacheError.remoteChanged }
        try Task.checkCancellation()

        // Editors can replace a file while the network operation is in flight. Keep it if its content changed.
        if let previous, let priorStat = fileStat(path(previous, directory)), Identity(priorStat) != previous.file {
            guard try await unchanged(previous, at: path(previous, directory)) else { throw FileCacheError.locallyEdited }
        }
        return try await publish(temporary, entry: confirmed, digest: digest, previous: previous, directory: directory,
                                 pinned: pin || (previous?.pinned ?? false), accessed: clock(), validated: clock())
    }

    /// Imports a completed Finder GET with no network calls. The relay retains ownership of its input.
    @discardableResult
    func adoptDownload(_ entry: DAVEntry, credentials: DAVAccessCredentials, file: URL, receivedAt: Date,
                       expectedSHA256: String? = nil) async throws -> Bool {
        let directory = try location(entry.url, credentials)
        guard !entry.isDirectory, file.isFileURL, let before = fileStat(file),
              let size = entry.size, size == before.st_size else { throw FileCacheError.wrongLength }
        try createStorage(directory)
        let lock = try await lockDirectory(directory)
        defer { release(lock) }
        cleanInterruptedDownloads(directory)
        let previous = try active(directory)
        if var prior = previous {
            let file = path(prior, directory)
            guard try await unchanged(prior, at: file) else { return false }
            if sameVersion(prior.entry, entry) {
                prior.accessed = max(prior.accessed, min(receivedAt, clock()))
                prior.validated = max(prior.validated, min(receivedAt, clock()))
                try save(prior, directory)
                return false
            }
            guard !prior.pinned, receivedAt > prior.validated else { return false }
            if let a = prior.entry.modifiedAt, let b = entry.modifiedAt, b <= a { return false }
            if prior.entry.etag == nil && prior.entry.modifiedAt == nil && entry.etag == nil && entry.modifiedAt == nil { return false }
        }
        let staging = directory.appendingPathComponent("incoming-" + UUID().uuidString)
        defer { _ = Darwin.unlink(staging.path) }
        let digest = try await hashFile(file, copyingTo: staging)
        guard let after = fileStat(file), Identity(after) == Identity(before),
              expectedSHA256.map({ $0.lowercased() == digest }) ?? true else { throw FileCacheError.wrongLength }
        guard chmod(staging.path, 0o400) == 0 else { throw FileCacheError.unavailable }
        if let prior = previous, !(try await unchanged(prior, at: path(prior, directory))) { return false }
        try Task.checkCancellation()
        let timestamp = min(receivedAt, clock())
        _ = try await publish(staging, entry: entry, digest: digest, previous: previous, directory: directory,
                              pinned: false, accessed: timestamp, validated: timestamp)
        return true
    }

    private func publish(_ staging: URL, entry: DAVEntry, digest: String, previous: Record?, directory: URL,
                         pinned: Bool, accessed: Date, validated: Date) async throws -> URL {
        let generation = UUID()
        let name = localName(entry.name)
        let version = directory.appendingPathComponent("version-" + generation.uuidString, isDirectory: true)
        try fm.createDirectory(at: version, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let published = version.appendingPathComponent(name)
        var committed = false
        defer {
            if !committed {
                _ = Darwin.unlink(published.path)
                _ = Darwin.rmdir(version.path)
            }
        }
        try fm.moveItem(at: staging, to: published)
        guard let stat = fileStat(published), entry.size.map({ $0 == stat.st_size }) ?? true else { throw FileCacheError.wrongLength }
        let record = Record(entry: entry, generation: generation, localName: name, digest: digest, file: Identity(stat),
                            pinned: pinned, accessed: accessed, validated: validated)
        try save(record, directory)
        committed = true
        if let previous {
            // The new copy is published. Only discard the previous generation's verified payload.
            try? await discardVerified(previous, directory: directory)
        }
        return published
    }


    func openCached(_ entry: DAVEntry, credentials: DAVAccessCredentials) async throws -> URL {
        let directory = try location(entry.url, credentials)
        guard existingDirectory(directory) else { throw FileCacheError.missing }
        let lock = try await lockDirectory(directory)
        defer { release(lock) }
        guard var record = try active(directory) else { throw FileCacheError.missing }
        record.accessed = clock()
        try save(record, directory)
        return path(record, directory)
    }

    func setPinned(_ pinned: Bool, entry: DAVEntry, credentials: DAVAccessCredentials) async throws {
        let directory = try location(entry.url, credentials)
        if existingDirectory(directory) {
            let lock = try await lockDirectory(directory)
            do {
                if var record = try active(directory) {
                    record.pinned = pinned
                    record.accessed = clock()
                    try save(record, directory)
                    release(lock)
                    return
                }
                release(lock)
            } catch { release(lock); throw error }
        }
        guard pinned else { return }
        _ = try await obtain(entry, credentials: credentials, pin: true)
    }

    func discardPartial(_ id: UUID, url: URL, account: String, endpoint: URL, username: String) async throws {
        let directory = accountDirectory(account: account, endpoint: endpoint, username: username)
            .appendingPathComponent(try itemKey(url, under: endpoint), isDirectory: true)
        guard existingDirectory(directory) else { return }
        let lock = try await lockDirectory(directory)
        defer { release(lock) }
        DownloadCheckpoint(directory: directory, transfer: id).clear()
    }

    func evict(_ entry: DAVEntry, credentials: DAVAccessCredentials) async throws {
        let directory = try location(entry.url, credentials)
        guard existingDirectory(directory) else { return }
        let lock = try await lockDirectory(directory)
        defer { release(lock) }
        guard let record = try active(directory) else { return }
        try await discardVerified(record, directory: directory)
        try fm.removeItem(at: manifest(directory))
    }

    /// Resolve a recorded remote target only inside the private offline cache.
    func recentUploadCopy(id: UUID, remote: URL, account: String, endpoint: URL, username: String,
                          verify: UploadReleaseVerification? = nil,
                          beforeRelease: @Sendable (URL) async throws -> Void = { _ in }) async throws -> UploadCopyResult {
        let accountPath = accountDirectory(account: account, endpoint: endpoint, username: username)
        let directory = accountPath.appendingPathComponent(try itemKey(remote, under: endpoint), isDirectory: true)
        guard existingDirectory(directory) else { return .init(id: id, state: .cloudOnly) }
        guard let lock = try tryLock(directory) else {
            return .init(id: id, state: .protected, message: tr("应用正在使用本地副本。"))
        }
        var heldLock: Int32? = lock
        defer { if let heldLock { release(heldLock) } }
        guard let record = try active(directory), let local = fileStat(path(record, directory)) else {
            return .init(id: id, state: .cloudOnly)
        }
        guard try itemKey(record.entry.url, under: endpoint) == directory.lastPathComponent else {
            return .init(id: id, state: .protected, message: tr("本机索引无法确认副本身份。"))
        }
        let bytes = max(0, Int64(local.st_blocks)) * 512
        guard record.pinned == false else { return .init(id: id, state: .retained, bytes: bytes) }
        guard Identity(local) == record.file, local.st_nlink == 1 else {
            return .init(id: id, state: .protected, bytes: bytes, message: tr("副本有本地更改或其他链接，已保留。"))
        }
        guard let verify else { return .init(id: id, state: .available, bytes: bytes) }
        guard verify.remote == remote, verify.credentials.connectionID == account, verify.credentials.endpoint == endpoint,
              verify.credentials.username == username, verify.matchesVersion(record.entry) else { throw UploadReleaseError.versionChanged }
        guard record.digest == verify.fingerprint.hex else { throw UploadReleaseError.localMismatch }
        release(lock)
        heldLock = nil
        let file = path(record, directory)
        try await beforeRelease(file)
        guard try await hashFile(file) == verify.fingerprint.hex else { throw UploadReleaseError.localMismatch }
        try await verify.verifyCloud()
        try await beforeRelease(file)
        try Task.checkCancellation()
        guard let finalLock = try tryLock(directory) else { throw UploadReleaseError.pending }
        heldLock = finalLock
        guard let current = try active(directory), current.generation == record.generation, !current.pinned,
              current.accessed == record.accessed, let final = fileStat(file), Identity(final) == Identity(local),
              final.st_nlink == 1, (final.st_flags & UInt32(SF_DATALESS)) == 0 else { throw UploadReleaseError.pending }
        try unlinkVerified(file)
        try fm.removeItem(at: manifest(directory))
        return .init(id: id, state: .released, bytes: bytes, message: tr("云端和本机 SHA-256 均与上传原件一致。"))
    }

    func status(_ entry: DAVEntry, credentials: DAVAccessCredentials) async throws -> LocalCacheStatus? {
        let directory = try location(entry.url, credentials)
        return try currentStatus(directory)
    }

    func stored(credentials: DAVAccessCredentials) async throws -> [LocalCacheStatus] {
        let bucket = accountDirectory(credentials)
        return try directories(bucket).compactMap { child in
            guard let status = try currentStatus(child), (try? location(status.entry.url, credentials).standardizedFileURL.path) == child.standardizedFileURL.path else { return nil }
            return status
        }.sorted { $0.lastAccess > $1.lastAccess }
    }

    func entry(forRemoteURL url: URL, credentials: DAVAccessCredentials) async throws -> DAVEntry? {
        try currentStatus(location(url, credentials))?.entry
    }

    func entry(forLocalFile url: URL, credentials: DAVAccessCredentials) async throws -> DAVEntry? {
        guard url.isFileURL else { return nil }
        let normalized = url.standardizedFileURL
        let directory = normalized.deletingLastPathComponent().deletingLastPathComponent()
        guard directory.deletingLastPathComponent().standardizedFileURL.path == accountDirectory(credentials).standardizedFileURL.path,
              let item = try currentStatus(directory), item.url.standardizedFileURL.path == normalized.path,
              try location(item.entry.url, credentials).path == directory.path else { return nil }
        return item.entry
    }

    /// Count active payloads, unfinished transfers and retained previous generations without opening their contents.
    func diskUsage(credentials: DAVAccessCredentials) async throws -> CacheDiskUsage {
        try await diskUsage(account: credentials.connectionID, endpoint: credentials.endpoint, username: credentials.username)
    }

    func diskUsage(account: String, endpoint: URL, username: String) async throws -> CacheDiskUsage {
        let bucket = accountDirectory(account: account, endpoint: endpoint, username: username)
        var allocation = CacheAllocation()
        var metadata = stat()
        guard lstat(bucket.path, &metadata) == 0 else {
            if errno == ENOENT { return allocation.usage(available: availableSpace(bucket)) }
            throw FileCacheError.unavailable
        }
        guard (metadata.st_mode & S_IFMT) == S_IFDIR, metadata.st_uid == getuid() else { throw FileCacheError.unsafe }
        for directory in try directories(bucket) {
            try Task.checkCancellation()
            do {
                let access: Int32?
                do { access = try tryLock(directory) }
                catch { access = nil; allocation.partial = true }
                defer { if let access { release(access) } }
                let record: Record?
                do { record = try active(directory) }
                catch { record = nil; allocation.partial = true }
                let current = record.flatMap { record in
                    (try? itemKey(record.entry.url, under: endpoint)) == directory.lastPathComponent ? record : nil
                }
                for member in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                    let name = member.lastPathComponent
                    let incoming = name.hasPrefix("incoming-") && UUID(uuidString: String(name.dropFirst(9))) != nil
                    if incoming || (member.pathExtension == "part" && DownloadCheckpoint.transferID(for: member) != nil),
                       let status = fileStat(member) {
                        allocation.add(status, as: .protected, reason: tr("下载中或保留的断点"))
                    } else if name.hasPrefix("version-"), UUID(uuidString: String(name.dropFirst(8))) != nil, existingDirectory(member) {
                        for payload in try fm.contentsOfDirectory(at: member, includingPropertiesForKeys: nil) {
                            guard let info = fileStat(payload) else { allocation.partial = true; continue }
                            if let record = current, name == "version-" + record.generation.uuidString, payload.lastPathComponent == record.localName {
                                let clean = access != nil && Identity(info) == record.file && (info.st_flags & UInt32(SF_DATALESS)) == 0
                                let kind: CacheAllocation.Kind = record.pinned ? .held : (clean ? .reclaimable : .protected)
                                allocation.add(info, as: kind, reason: kind == .protected ? (access == nil ? tr("副本正在使用") : tr("副本有本地更改")) : nil)
                            } else {
                                allocation.add(info, as: .protected, reason: tr("保留的旧版本或索引异常"))
                            }
                        }
                    }
                }
            } catch { allocation.partial = true }
        }
        return allocation.usage(available: availableSpace(bucket))
    }

    /// Discover local candidates, then recheck the record and free space under its lock before removal.
    func prune(reserveGiB: Int = 0) async throws {
        let threshold = CacheDiskPressure.bytes(reserveGiB)
        var candidates: [(directory: URL, access: Date)] = []
        for bucket in try directories(root) {
            for directory in try directories(bucket) {
                try Task.checkCancellation()
                guard let lock = try tryLock(directory) else { continue }
                defer { release(lock) }
                cleanInterruptedDownloads(directory)
                for item in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                    guard let id = DownloadCheckpoint.transferID(for: item), let info = fileStat(item) else { continue }
                    let checkpoint = DownloadCheckpoint(directory: directory, transfer: id)
                    let modified = fileStat(checkpoint.part)?.st_mtimespec.tv_sec ?? info.st_mtimespec.tv_sec
                    if clock().timeIntervalSince1970 - Double(modified) > 7 * Self.lifetime
                        || threshold > 0 && (availableSpace(directory) ?? .max) < threshold {
                        checkpoint.clear()
                    }
                }
                guard let status = try? currentStatus(directory), let expiry = status.expiresAt else { continue }
                if expiry <= clock() || threshold > 0 && (availableSpace(directory) ?? .max) < threshold {
                    candidates.append((directory, status.lastAccess))
                }
            }
        }
        for candidate in candidates.sorted(by: { $0.access < $1.access }) {
            try Task.checkCancellation()
            let directory = candidate.directory
            guard let lock = try tryLock(directory) else { continue }
            defer { release(lock) }
            do {
                guard let record = try active(directory), !record.pinned,
                      let status = try currentStatus(directory), status.lastAccess == candidate.access,
                      let expiry = status.expiresAt,
                      expiry <= clock() || threshold > 0 && (availableSpace(directory) ?? .max) < threshold else { continue }
                if expiry > clock() {
                    guard let local = fileStat(status.url), Identity(local) == record.file else { continue }
                }
                try await discardVerified(record, directory: directory)
                try fm.removeItem(at: manifest(directory))
            } catch let error as POSIXError where error.code == .EBUSY { continue }
            catch FileCacheError.locallyEdited { continue }
            catch FileCacheError.unsafe { continue }
        }
    }

    private func accountDirectory(_ c: DAVAccessCredentials) -> URL {
        accountDirectory(account: c.connectionID, endpoint: c.endpoint, username: c.username)
    }

    private func accountDirectory(account: String, endpoint: URL, username: String) -> URL {
        let key = [account, endpoint.absoluteString, username].joined(separator: "\0")
        return root.appendingPathComponent(digestText(key), isDirectory: true)
    }

    private func location(_ url: URL, _ c: DAVAccessCredentials) throws -> URL {
        accountDirectory(c).appendingPathComponent(try itemKey(url, under: c.endpoint), isDirectory: true)
    }

    private func itemKey(_ url: URL, under endpoint: URL) throws -> String {
        try DAVFiles.validateTarget(url, under: endpoint)
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { throw DAVFileError.invalidPath }
        let key = parts.percentEncodedPath.split(separator: "/").map { String($0).removingPercentEncoding ?? String($0) }.joined(separator: "/")
        return digestText(key)
    }

    private func digestText(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
    private func manifest(_ directory: URL) -> URL { directory.appendingPathComponent("record.json") }
    private func path(_ record: Record, _ directory: URL) -> URL {
        directory.appendingPathComponent("version-" + record.generation.uuidString, isDirectory: true).appendingPathComponent(record.localName)
    }

    private func localName(_ name: String) -> String {
        var value = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        value = value.components(separatedBy: .controlCharacters).joined(separator: "_")
        if value.isEmpty || value.hasPrefix(".") { value = "_" + value }
        if value.utf8.count > 235 {
            let ext = (value as NSString).pathExtension
            let suffix = !ext.isEmpty && ext.utf8.count <= 30 ? "." + ext : ""
            var stem = ""
            for character in value {
                let addition = String(character)
                if stem.utf8.count + addition.utf8.count > 235 - suffix.utf8.count { break }
                stem += addition
            }
            value = (stem.isEmpty ? "file" : stem) + suffix
        }
        return value
    }

    private func active(_ directory: URL) throws -> Record? {
        guard existingDirectory(directory) else { return nil }
        let metadata = manifest(directory)
        guard let stat = fileStat(metadata) else { return nil }
        guard stat.st_size <= 131072 else { throw FileCacheError.unsafe }
        let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: metadata))
        guard record.localName == localName(record.localName),
              existingDirectory(path(record, directory).deletingLastPathComponent()) else { throw FileCacheError.unsafe }
        guard fileStat(path(record, directory)) != nil else { return nil }
        return record
    }

    private func save(_ record: Record, _ directory: URL) throws {
        try JSONEncoder().encode(record).write(to: manifest(directory), options: [.atomic])
        _ = chmod(manifest(directory).path, 0o600)
    }

    private func currentStatus(_ directory: URL) throws -> LocalCacheStatus? {
        guard let record = try active(directory) else { return nil }
        let local = path(record, directory)
        guard let info = fileStat(local) else { return nil }
        let atime = Date(timeIntervalSince1970: Double(info.st_atimespec.tv_sec) + Double(info.st_atimespec.tv_nsec) / 1e9)
        let accessed = max(record.accessed, atime)
        return LocalCacheStatus(entry: record.entry, url: local, isPinned: record.pinned, byteCount: info.st_size,
                                lastAccess: accessed, validatedAt: record.validated,
                                expiresAt: record.pinned ? nil : accessed.addingTimeInterval(Self.lifetime))
    }

    private func sameVersion(_ old: DAVEntry, _ new: DAVEntry) -> Bool {
        guard consistent(old, new) else { return false }
        if let tag = old.etag, !tag.isEmpty, tag == new.etag { return true }
        return old.modifiedAt != nil && old.modifiedAt == new.modifiedAt && old.size != nil && old.size == new.size
    }

    private func consistent(_ a: DAVEntry, _ b: DAVEntry) -> Bool {
        if let x = a.etag, let y = b.etag, x != y { return false }
        if let x = a.modifiedAt, let y = b.modifiedAt, x != y { return false }
        if let x = a.size, let y = b.size, x != y { return false }
        return true
    }

    private func offline(_ error: Error) -> Bool {
        guard case DAVProbeError.network(let code) = error else { return false }
        return [NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorTimedOut,
                NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed].contains(code)
    }

    private func fileStat(_ url: URL) -> stat? {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid() else { return nil }
        return info
    }

    private func existingDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR && info.st_uid == getuid()
    }

    private func directories(_ url: URL) throws -> [URL] {
        guard existingDirectory(url) else { return [] }
        return try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil).filter { item in
            let name = item.lastPathComponent
            return name.utf8.count == 64 && name.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
                && existingDirectory(item)
        }
    }

    private func createStorage(_ directory: URL) throws {
        for item in [root, directory.deletingLastPathComponent(), directory] {
            try fm.createDirectory(at: item, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard existingDirectory(item) else { throw FileCacheError.unsafe }
        }
    }

    private func tryLock(_ directory: URL) throws -> Int32? {
        let fd = Darwin.open(directory.appendingPathComponent(".lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw FileCacheError.unavailable }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { return fd }
        let error = errno
        close(fd)
        guard error == EWOULDBLOCK else { throw FileCacheError.unavailable }
        return nil
    }

    private func lockDirectory(_ directory: URL) async throws -> Int32 {
        while true {
            try Task.checkCancellation()
            if let fd = try tryLock(directory) { return fd }
            try await Task.sleep(for: .milliseconds(90))
        }
    }

    private func release(_ fd: Int32) { _ = flock(fd, LOCK_UN); _ = close(fd) }

    private func cleanInterruptedDownloads(_ directory: URL) {
        let items = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for item in items where item.lastPathComponent.hasPrefix("incoming-") {
            if UUID(uuidString: String(item.lastPathComponent.dropFirst("incoming-".count))) != nil { _ = unlinkat(AT_FDCWD, item.path, AT_NODELETEBUSY) }
        }
    }

    private func hashFile(_ file: URL, copyingTo destination: URL? = nil) async throws -> String {
        let worker = Task.detached(priority: .utility) {
            let sourceFD = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard sourceFD >= 0 else { throw FileCacheError.unavailable }
            let handle = FileHandle(fileDescriptor: sourceFD, closeOnDealloc: true)
            let output: FileHandle?
            if let destination {
                let targetFD = Darwin.open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard targetFD >= 0 else { throw FileCacheError.unavailable }
                output = FileHandle(fileDescriptor: targetFD, closeOnDealloc: true)
            } else { output = nil }
            defer { try? handle.close(); try? output?.close() }
            var digest = SHA256()
            while true {
                try Task.checkCancellation()
                guard let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty else { break }
                digest.update(data: chunk)
                try output?.write(contentsOf: chunk)
            }
            try output?.synchronize()
            return digest.finalize().map { String(format: "%02x", $0) }.joined()
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    private func unchanged(_ record: Record, at file: URL) async throws -> Bool {
        guard let before = fileStat(file) else { return false }
        if Identity(before) == record.file { return true }
        guard before.st_size == record.file.size else { return false }
        let digest = try await hashFile(file)
        guard let after = fileStat(file), Identity(before) == Identity(after) else { return false }
        return digest == record.digest
    }

    private func discardVerified(_ record: Record, directory: URL) async throws {
        let file = path(record, directory)
        guard let before = fileStat(file), before.st_size == record.file.size, before.st_nlink == 1,
              (before.st_flags & UInt32(SF_DATALESS)) == 0 else { throw FileCacheError.locallyEdited }
        // Hash before every deliberate removal, even if length and timestamps appear unchanged.
        let digest = try await hashFile(file)
        guard digest == record.digest, let after = fileStat(file), Identity(after) == Identity(before) else { throw FileCacheError.locallyEdited }
        try Task.checkCancellation()
        try unlinkVerified(file)
    }

    private func unlinkVerified(_ file: URL) throws {
        // Atomically refuse deletion if another process still has the payload open.
        guard unlinkat(AT_FDCWD, file.path, AT_NODELETEBUSY) == 0 else {
            if errno == EBUSY { throw POSIXError(.EBUSY) }
            throw FileCacheError.unavailable
        }
        _ = Darwin.rmdir(file.deletingLastPathComponent().path)
    }
}
