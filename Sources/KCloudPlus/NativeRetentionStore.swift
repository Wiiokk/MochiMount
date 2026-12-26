import CryptoKit
import Darwin
import FileProvider
import Foundation

/// One small record per hydrated or explicitly retained item. Enumeration of cloud-only
/// children never creates a record. These files stay in the extension's own container.
struct NativeRetentionStore {
    struct Record: Codable {
        let identifier: String
        var pinned: Bool
        var accessed: Date
        var name: String?
        var isDirectory: Bool?
        var keepUntil: Date?
        var recent: [Date]?

        func accesses(at now: Date) -> [Date] {
            (recent ?? []).filter { now.timeIntervalSince($0) >= 0 && now.timeIntervalSince($0) < 7 * 86400 }
        }

        func isHeld(at now: Date) -> Bool { pinned || (keepUntil.map { $0 > now } ?? false) }
    }
    private let directory: URL
    private static let lock = NSLock()
    private let clock: @Sendable () -> Date
    init(account: String, base: URL? = nil, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.clock = clock
        let bucket = Self.key(account)
        directory = (base ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])
            .appendingPathComponent("KCloud/Retention/" + bucket, isDirectory: true)
    }
    private static func key(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private func file(_ id: NSFileProviderItemIdentifier) -> URL {
        directory.appendingPathComponent(Self.key(id.rawValue)).appendingPathExtension("json")
    }
    // Unknown pin state cannot be treated as a new unpinned record on access.
    private func readRecord(_ id: NSFileProviderItemIdentifier) throws -> Record? {
        do {
            let value = try JSONDecoder().decode(Record.self, from: Data(contentsOf: file(id)))
            guard value.identifier == id.rawValue else { throw CocoaError(.fileReadCorruptFile) }
            return value
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }
    private func record(_ id: NSFileProviderItemIdentifier) -> Record? { try? readRecord(id) }
    func isPinned(_ id: NSFileProviderItemIdentifier) -> Bool {
        Self.lock.withLock { record(id)?.isHeld(at: clock()) == true }
    }
    func pinnedIdentifiers() -> Set<String> {
        Self.lock.withLock {
            let names = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            return Set(names.compactMap { file in
                guard file.pathExtension == "json", let data = try? Data(contentsOf: file),
                      let entry = try? JSONDecoder().decode(Record.self, from: data), entry.isHeld(at: clock()) else { return nil }
                return entry.identifier
            })
        }
    }
    func readinessPins(includeFiles: Bool = false) throws -> [Record] {
        try Self.lock.withLock {
            let files: [URL]
            do { files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
            return try files.compactMap { file in
                try Task.checkCancellation()
                guard file.pathExtension == "json" else { return nil }
                let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: file))
                guard self.file(.init(record.identifier)).lastPathComponent == file.lastPathComponent else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                return record.isHeld(at: clock()) && (includeFiles || record.isDirectory != false) ? record : nil
            }
        }
    }

    private var policyURL: URL { directory.appendingPathComponent("storage.policy") }

    private func readPolicy() throws -> FinderCachePolicy {
        do {
            let policy = try JSONDecoder().decode(FinderCachePolicy.self, from: Data(contentsOf: policyURL))
            guard policy.valid else { throw CocoaError(.fileReadCorruptFile) }
            return policy
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return FinderCachePolicy() }
    }

    func storagePolicy() throws -> FinderCachePolicy { try Self.lock.withLock { try readPolicy() } }

    func updateStoragePolicy(_ change: (inout FinderCachePolicy) -> Void) throws -> FinderCachePolicy {
        try Self.lock.withLock {
            var policy = try readPolicy()
            change(&policy)
            guard policy.valid else { throw CocoaError(.fileWriteInvalidFileName) }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(policy).write(to: policyURL, options: .atomic)
            return policy
        }
    }

    /// Corrupt rules or unreadable pin state must never default to an eviction.
    private func permitted(_ chain: [NSFileProviderItemIdentifier], automatic: Bool) -> Bool {
        guard !chain.isEmpty else { return false }
        if automatic {
            guard let policy = try? readPolicy(), !policy.excludes(chain.map(\.rawValue)) else { return false }
        }
        for id in chain {
            do {
                if try readRecord(id)?.isHeld(at: clock()) == true { return false }
            } catch { return false }
        }
        return true
    }

    func allowsRelease(_ chain: [NSFileProviderItemIdentifier], automatic: Bool = true) -> Bool {
        Self.lock.withLock { permitted(chain, automatic: automatic) }
    }

    func pinSettings(_ id: NSFileProviderItemIdentifier) -> (permanent: Bool, until: Date?) {
        Self.lock.withLock {
            let item = record(id)
            return (item?.pinned == true, item?.keepUntil.flatMap { $0 > clock() ? $0 : nil })
        }
    }

    func setDeadline(_ id: NSFileProviderItemIdentifier, until: Date?, name: String?, isDirectory: Bool?) throws {
        try Self.lock.withLock {
            if let until, until <= clock() { throw NSError(domain: "MochiMount.Retention", code: 2, userInfo: [NSLocalizedDescriptionKey: tr("请选择今天或之后的保留日期。")]) }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var item = try readRecord(id) ?? Record(identifier: id.rawValue, pinned: false, accessed: clock())
            item.keepUntil = until
            if let name { item.name = name }
            if let isDirectory { item.isDirectory = isDirectory }
            try JSONEncoder().encode(item).write(to: file(id), options: .atomic)
        }
    }

    func expiredDeadlines() throws -> [Record] {
        let files: [URL]
        do { files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
        return try files.compactMap { url in
            guard url.pathExtension == "json" else { return nil }
            try Task.checkCancellation()
            let value = try JSONDecoder().decode(Record.self, from: Data(contentsOf: url))
            return value.keepUntil.map { $0 <= clock() } == true ? value : nil
        }
    }

    func acknowledgeExpiry(_ old: Record) throws {
        try Self.lock.withLock {
            let id = NSFileProviderItemIdentifier(old.identifier)
            guard var value = record(id), value.keepUntil == old.keepUntil else { return }
            value.keepUntil = nil
            try JSONEncoder().encode(value).write(to: file(id), options: .atomic)
        }
    }

    func policy(for id: NSFileProviderItemIdentifier) -> NSFileProviderContentPolicy {
        if isPinned(id) { return .downloadEagerlyAndKeepDownloaded }
        return id == .rootContainer ? .downloadLazily : .inherited
    }
    func recordAccess(_ id: NSFileProviderItemIdentifier) { try? set(id, pinned: nil) }
    func recentUsage(_ id: NSFileProviderItemIdentifier) throws -> (last: Date?, count: Int) {
        try Self.lock.withLock {
            let saved = try readRecord(id)
            return (saved?.accessed, saved?.accesses(at: clock()).count ?? 0)
        }
    }
    func set(_ id: NSFileProviderItemIdentifier, pinned: Bool?, name: String? = nil, isDirectory: Bool? = nil) throws {
        try Self.lock.withLock {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var item = try readRecord(id) ?? Record(identifier: id.rawValue, pinned: false, accessed: clock())
            item.accessed = clock()
            if pinned == nil {
                var times = item.accesses(at: item.accessed)
                if times.last.map({ item.accessed.timeIntervalSince($0) >= 1800 }) ?? true { times.append(item.accessed) }
                item.recent = Array(times.suffix(24))
            }
            if let pinned { item.pinned = pinned; if pinned { item.keepUntil = nil } }
            if let name { item.name = name }
            if let isDirectory { item.isDirectory = isDirectory }
            try JSONEncoder().encode(item).write(to: file(id), options: .atomic)
        }
    }
    func expired(before cutoff: Date) -> [Record] {
        let names = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return names.compactMap { url in
            guard !Task.isCancelled, url.pathExtension == "json", let data = try? Data(contentsOf: url),
                  let item = try? JSONDecoder().decode(Record.self, from: data), !item.isHeld(at: clock()), item.accessed < cutoff else { return nil }
            return item
        }
    }

    /// Check both the file and its current parents again after resolving its URL.
    /// During that await the file may have been opened, pinned, or moved under a pinned folder.
    private func stillEvictable(_ old: Record, ancestors: [NSFileProviderItemIdentifier]) -> Bool {
        Self.lock.withLock {
            guard let current = record(.init(old.identifier)), !current.isHeld(at: clock()), current.accessed == old.accessed else { return false }
            return permitted(ancestors, automatic: true)
        }
    }

    /// A manual release ignores cache age. File Provider checks for open files and
    /// uncommitted local edits, including every child of a selected directory.
    func release(_ id: NSFileProviderItemIdentifier,
                 ancestors: (NSFileProviderItemIdentifier) throws -> [NSFileProviderItemIdentifier],
                 evict: (NSFileProviderItemIdentifier) async throws -> Void,
                 download: (NSFileProviderItemIdentifier) async throws -> Void) async throws {
        let retained = NSError(domain: "MochiMount.Retention", code: 1, userInfo: [
            NSLocalizedDescriptionKey: tr("请先取消此项目或上级文件夹的保留设置，再释放访达本地副本。")
        ])
        guard allowsRelease(try ancestors(id), automatic: false) else { throw retained }
        let previous = Self.lock.withLock { record(id) }
        try Task.checkCancellation()
        do {
            try await evict(id)
        } catch {
            let failure = error as NSError
            let explanation: String
            switch (failure.domain, failure.code) {
            case (NSPOSIXErrorDomain, Int(EBUSY)):
                explanation = tr("文件正在使用。请关闭预览或打开它的应用，再释放本地副本。")
            case (NSFileProviderErrorDomain, NSFileProviderError.unsyncedEdits.rawValue):
                explanation = tr("本地修改尚未上传。请等待访达同步完成，再释放本地副本。")
            case (NSFileProviderErrorDomain, NSFileProviderError.nonEvictable.rawValue):
                explanation = tr("访达仍在保留此项目。请检查项目和上级文件夹的保留设置，待访达更新后再试。")
            case (NSFileProviderErrorDomain, NSFileProviderError.nonEvictableChildren.rawValue):
                explanation = tr("文件夹中有项目正在使用、尚未同步或被长期保留。请处理这些项目后再试。")
            default: throw error
            }
            throw NSError(domain: failure.domain, code: failure.code, userInfo: [
                NSLocalizedDescriptionKey: explanation, NSUnderlyingErrorKey: failure
            ])
        }
        if try ancestors(id).contains(where: isPinned) {
            // Another action retained this file or a parent while the system was releasing it.
            try await download(id)
            throw retained
        }
        if let previous { removeIfUnchanged(previous) }
    }

    func prune(before cutoff: Date, maxAgeHours: Int? = nil, ancestors: (NSFileProviderItemIdentifier) throws -> [NSFileProviderItemIdentifier],
               visibleURL: (NSFileProviderItemIdentifier) async throws -> URL,
               evict: (NSFileProviderItemIdentifier) async throws -> Void,
               download: (NSFileProviderItemIdentifier) async throws -> Void) async {
        guard !Task.isCancelled else { return }
        guard let initial = try? storagePolicy() else { return }
        let smart = initial.smart
        let now = clock()
        let scanCutoff = smart == nil || maxAgeHours == nil ? cutoff : max(cutoff, now.addingTimeInterval(-21600))
        for old in expired(before: scanCutoff) {
            guard !Task.isCancelled else { return }
            let id = NSFileProviderItemIdentifier(old.identifier)
            do {
                guard stillEvictable(old, ancestors: try ancestors(id)) else { continue }
                let url = try await visibleURL(id)
                let scope = url.startAccessingSecurityScopedResource()
                defer { if scope { url.stopAccessingSecurityScopedResource() } }
                try Task.checkCancellation()
                var state = stat()
                guard lstat(url.path, &state) == 0 else { continue }
                let fileType = state.st_mode & S_IFMT
                if fileType == S_IFDIR { removeIfUnchanged(old); continue }
                guard fileType == S_IFREG, state.st_nlink == 1 else { continue }
                if (state.st_flags & UInt32(SF_DATALESS)) != 0 { removeIfUnchanged(old); continue }
                let access = state.st_atimespec
                let read = Date(timeIntervalSince1970: Double(access.tv_sec) + Double(access.tv_nsec) / 1_000_000_000)
                var effective = cutoff
                if let smart, let maxAgeHours {
                    let hours = smart.hours(name: url.lastPathComponent, fallback: maxAgeHours, frequent: old.accesses(at: now).count >= 3)
                    effective = now.addingTimeInterval(-Double(hours) * 3600)
                }
                guard max(read, old.accessed) < effective, try storagePolicy() == initial,
                      stillEvictable(old, ancestors: try ancestors(id)) else { continue }
                try Task.checkCancellation()
                try await evict(id)
                if try ancestors(id).contains(where: isPinned) {
                    // The keep action may have arrived while File Provider was already evicting.
                    try await download(id)
                } else {
                    removeIfUnchanged(old)
                }
            } catch {
                if (error as NSError).domain == NSFileProviderErrorDomain && (error as NSError).code == NSFileProviderError.noSuchItem.rawValue {
                    removeIfUnchanged(old)
                }
                // File Provider may defer eviction of open or unsynced items. Retry next pass.
            }
        }
    }

    struct PressureFile {
        let id: NSFileProviderItemIdentifier
        let accessed: Date
        fileprivate let device: dev_t
        fileprivate let inode: ino_t
        fileprivate let recordedAccess: Date?
        fileprivate let token: Data
    }

    func pressureFile(_ id: NSFileProviderItemIdentifier, info: stat) -> PressureFile {
        let access = Self.lock.withLock { record(id)?.accessed }
        let diskAccess = Date(timeIntervalSince1970: Double(info.st_atimespec.tv_sec) + Double(info.st_atimespec.tv_nsec) / 1e9)
        return PressureFile(id: id, accessed: max(diskAccess, access ?? .distantPast), device: info.st_dev,
                            inode: info.st_ino, recordedAccess: access, token: CacheResident.stamp(info))
    }

    func relievePressure(_ candidates: [PressureFile], threshold: Int64, available: () -> Int64?,
                         ancestors: (NSFileProviderItemIdentifier) throws -> [NSFileProviderItemIdentifier],
                         visibleURL: (NSFileProviderItemIdentifier) async throws -> URL,
                         evict: (NSFileProviderItemIdentifier) async throws -> Void) async throws {
        guard threshold > 0 else { return }
        for file in candidates.sorted(by: { $0.accessed < $1.accessed }) {
            try Task.checkCancellation()
            guard let remaining = available(), remaining < threshold else { break }
            do {
                let url = try await visibleURL(file.id)
                let scope = url.startAccessingSecurityScopedResource()
                defer { if scope { url.stopAccessingSecurityScopedResource() } }
                var info = stat()
                guard lstat(url.path, &info) == 0, info.st_dev == file.device, info.st_ino == file.inode,
                      (info.st_mode & S_IFMT) == S_IFREG, (info.st_flags & UInt32(SF_DATALESS)) == 0, info.st_nlink == 1,
                      file.token == CacheResident.stamp(info), allowsRelease(try ancestors(file.id)) else { continue }
                let current = pressureFile(file.id, info: info)
                guard current.recordedAccess == file.recordedAccess, current.accessed <= file.accessed else { continue }
                try Task.checkCancellation()
                // File Provider atomically rejects open items and pending local edits; it owns the bytes.
                try await evict(file.id)
                if let access = file.recordedAccess { removeIfUnchanged(Record(identifier: file.id.rawValue, pinned: false, accessed: access)) }
            } catch is CancellationError { throw CancellationError() }
            catch { continue }
        }
    }

    func removeIfUnchanged(_ old: Record) {
        Self.lock.withLock {
            let id = NSFileProviderItemIdentifier(old.identifier)
            if let item = record(id), !item.isHeld(at: clock()), item.accessed == old.accessed { try? FileManager.default.removeItem(at: file(id)) }
        }
    }
}
