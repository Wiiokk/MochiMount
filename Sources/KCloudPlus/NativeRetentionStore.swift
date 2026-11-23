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
    private func record(_ id: NSFileProviderItemIdentifier) -> Record? {
        guard let data = try? Data(contentsOf: file(id)) else { return nil }
        return try? JSONDecoder().decode(Record.self, from: data)
    }
    func isPinned(_ id: NSFileProviderItemIdentifier) -> Bool {
        Self.lock.withLock { record(id)?.pinned == true }
    }
    func pinnedIdentifiers() -> Set<String> {
        Self.lock.withLock {
            let names = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            return Set(names.compactMap { file in
                guard file.pathExtension == "json", let data = try? Data(contentsOf: file),
                      let entry = try? JSONDecoder().decode(Record.self, from: data), entry.pinned else { return nil }
                return entry.identifier
            })
        }
    }
    func policy(for id: NSFileProviderItemIdentifier) -> NSFileProviderContentPolicy {
        if isPinned(id) { return .downloadEagerlyAndKeepDownloaded }
        return id == .rootContainer ? .downloadLazily : .inherited
    }
    func recordAccess(_ id: NSFileProviderItemIdentifier) { try? set(id, pinned: nil) }
    func set(_ id: NSFileProviderItemIdentifier, pinned: Bool?) throws {
        try Self.lock.withLock {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var item = record(id) ?? Record(identifier: id.rawValue, pinned: false, accessed: clock())
            item.accessed = clock()
            if let pinned { item.pinned = pinned }
            try JSONEncoder().encode(item).write(to: file(id), options: .atomic)
        }
    }
    func expired(before cutoff: Date) -> [Record] {
        let names = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return names.compactMap { url in
            guard !Task.isCancelled, url.pathExtension == "json", let data = try? Data(contentsOf: url),
                  let item = try? JSONDecoder().decode(Record.self, from: data), !item.pinned, item.accessed < cutoff else { return nil }
            return item
        }
    }

    /// Check both the file and its current parents again after resolving its URL.
    /// During that await the file may have been opened, pinned, or moved under a pinned folder.
    private func stillEvictable(_ old: Record, ancestors: [NSFileProviderItemIdentifier]) -> Bool {
        Self.lock.withLock {
            guard let current = record(.init(old.identifier)), !current.pinned, current.accessed == old.accessed else { return false }
            return !ancestors.contains { record($0)?.pinned == true }
        }
    }

    func prune(before cutoff: Date, ancestors: (NSFileProviderItemIdentifier) throws -> [NSFileProviderItemIdentifier],
               visibleURL: (NSFileProviderItemIdentifier) async throws -> URL,
               evict: (NSFileProviderItemIdentifier) async throws -> Void,
               download: (NSFileProviderItemIdentifier) async throws -> Void) async {
        guard !Task.isCancelled else { return }
        for old in expired(before: cutoff) {
            guard !Task.isCancelled else { return }
            let id = NSFileProviderItemIdentifier(old.identifier)
            do {
                guard stillEvictable(old, ancestors: try ancestors(id)) else { continue }
                let url = try await visibleURL(id)
                try Task.checkCancellation()
                var state = stat()
                guard lstat(url.path, &state) == 0 else { continue }
                let fileType = state.st_mode & S_IFMT
                if fileType == S_IFDIR { removeIfUnchanged(old); continue }
                guard fileType == S_IFREG else { continue }
                if (state.st_flags & UInt32(SF_DATALESS)) != 0 { removeIfUnchanged(old); continue }
                let access = state.st_atimespec
                let read = Date(timeIntervalSince1970: Double(access.tv_sec) + Double(access.tv_nsec) / 1_000_000_000)
                guard read < cutoff, stillEvictable(old, ancestors: try ancestors(id)) else { continue }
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

    func removeIfUnchanged(_ old: Record) {
        Self.lock.withLock {
            let id = NSFileProviderItemIdentifier(old.identifier)
            if let item = record(id), !item.pinned, item.accessed == old.accessed { try? FileManager.default.removeItem(at: file(id)) }
        }
    }
}
