import CryptoKit
import Darwin
import Foundation

/// The journal is private to the extension. Its directory includes the DAV login and domain.
struct ProtectedTrash {
    enum Failure: LocalizedError {
        case busy, reserved, displaced, retry, changed, expired, noEntry, parent, occupied, storage
        var errorDescription: String? {
            switch self {
            case .busy: return "删除保护正在处理另一项操作，请稍后重试。"
            case .reserved: return "这是 MochiMount 的恢复目录，请在“最近删除”中恢复文件。"
            case .displaced: return "云端恢复目录缺少本机的归属标记。请在应用文件浏览器核对该目录，现有内容已保留。"
            case .retry: return "云端尚未确认这次移动。请刷新“最近删除”后重试。"
            case .changed: return "恢复副本已发生变化。云端内容已保留，请在应用文件浏览器中核对恢复目录。"
            case .expired: return "已超过恢复期限。"
            case .noEntry: return "这条删除记录已处理。"
            case .parent: return "原目录已移除。请先重建原目录，再点按恢复。"
            case .occupied: return "原位置已有同名项目。请先移走或改名，再重试恢复。"
            case .storage: return "无法读取或保存本机删除保护记录。"
            }
        }
    }
    private enum Phase: String, Codable { case moving, saved, restoring, purging, awaitingDeletion, changed }
    private struct Receipt: Codable {
        var id = UUID()
        let key: String
        let path: [String]
        let source: DAVEntry
        let proof: Data
        let deleted: Date
        var phase = Phase.moving
        var lastCleanupError: String?
        var lastCleanupAttempt: Date?
        var expires: Date { deleted.addingTimeInterval(TimeInterval(FinderTrashSnapshot.days) * 86400) }
        var slot: String {
            var leaf = source.name
            while leaf.utf8.count > 190 { leaf.removeLast() }
            return id.uuidString.lowercased() + "-" + leaf
        }
    }
    private struct Journal: Codable {
        var vault = "MochiMount-回收区-" + UUID().uuidString.lowercased()
        var marker = UUID()
        var owned = false
        var folders: [FinderTrashFolder] = []
        var receipts: [Receipt] = []
        var rules: FinderTrashSnapshot {
            .init(folders: folders, items: [], reservedDirectory: owned ? vault : nil)
        }
    }
    let credentials: DAVAccessCredentials
    private let directory: URL
    private let authorize: @Sendable () throws -> Void
    private var file: URL { directory.appendingPathComponent("journal.json") }

    init(_ c: DAVAccessCredentials, base: URL? = nil, authorize: @escaping @Sendable () throws -> Void = {}) {
        credentials = c
        self.authorize = authorize
        let root = base ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let scope = [c.connectionID, c.username, c.endpoint.absoluteString].joined(separator: "\u{0}")
        let digest = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
        directory = root.appendingPathComponent("KCloud+Provider/ProtectedTrash/" + digest, isDirectory: true)
    }

    static func path(_ url: URL, under endpoint: URL) throws -> [String] {
        try DAVFiles.validateTarget(url, under: endpoint)
        return Array(url.pathComponents.dropFirst(endpoint.pathComponents.count))
    }
    private func saved() throws -> Journal? {
        do { return try JSONDecoder().decode(Journal.self, from: Data(contentsOf: file)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        catch { throw Failure.storage }
    }
    func guardUserPath(_ url: URL) throws {
        let path = try Self.path(url, under: credentials.endpoint)
        if let journal = try saved(), journal.owned && path.first == journal.vault { throw Failure.reserved }
    }

    /// A user collection with a similar name, including one left by another Mac, is ordinary content.
    func visible<T>(_ rows: [T], url: (T) -> URL) async throws -> [T] {
        guard let journal = try saved(), journal.owned else { return rows }
        let ordinary = try rows.filter { try Self.path(url($0), under: credentials.endpoint).first != journal.vault }
        guard ordinary.count != rows.count else { return rows }
        // A permissions change on the vault must not make the rest of the account disappear.
        do { return try await hasMarker(journal) ? ordinary : rows }
        catch is CancellationError { throw CancellationError() }
        catch { return rows }
    }

    // A nonblocking file lock spans the MOVE and both durable state transitions. The kernel
    // releases it on extension termination. Never interpret a corrupt or inaccessible journal as opt-out.
    private func locked<T>(_ body: (inout Journal) async throws -> T) async throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(directory.appendingPathComponent("lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Failure.storage }
        defer { close(fd) }
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK else { throw Failure.storage }
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw Failure.busy }
            try await Task.sleep(for: .milliseconds(100))
        }
        var journal = try saved() ?? Journal()
        return try await body(&journal)
    }

    private func save(_ journal: Journal) throws {
        let bytes = try JSONEncoder().encode(journal)
        try bytes.write(to: file, options: .atomic)
    }

    typealias Lookup = (String) throws -> URL?
    private func refreshPaths(_ journal: inout Journal, lookup: Lookup) throws {
        var changed = false
        for i in journal.folders.indices {
            guard let url = try lookup(journal.folders[i].item) else { continue }
            let path = try Self.path(url, under: credentials.endpoint) + (journal.folders[i].anchorSuffix ?? [])
            if path != journal.folders[i].path { journal.folders[i].path = path; changed = true }
        }
        if changed { try save(journal) }
    }

    func protect(_ entry: DAVEntry, item: String) async throws {
        try guardUserPath(entry.url)
        let path = try Self.path(entry.url, under: credentials.endpoint)
        guard entry.isDirectory, !path.isEmpty else { throw DAVFileError.invalidPath }
        try await locked { journal in
            if journal.owned && path.first == journal.vault { throw Failure.reserved }
            try authorize()
            let previous = journal.folders.filter { ($0.item == item && $0.anchorSuffix == nil) || $0.path == path }
            let id = previous.first?.id ?? UUID()
            journal.folders.removeAll { ($0.item == item && $0.anchorSuffix == nil) || $0.path == path }
            journal.folders.append(FinderTrashFolder(id: id, item: item, path: path,
                enhancedVerification: previous.contains { $0.enhancedVerification == true }))
            try save(journal)
        }
    }

    func setVerification(_ id: UUID, enabled: Bool) async throws {
        try await locked { journal in
            try authorize()
            guard let i = journal.folders.firstIndex(where: { $0.id == id }) else { throw Failure.noEntry }
            journal.folders[i].enhancedVerification = enabled
            try save(journal)
        }
    }

    func needsVerification(at destination: URL, from original: URL? = nil, lookup: Lookup) async throws -> Bool {
        // Do not pay the locking cost on accounts without any enabled rule.
        guard try saved()?.folders.contains(where: { $0.enhancedVerification == true }) == true else { return false }
        let destinationPath = try Self.path(destination, under: credentials.endpoint)
        let originalPath = try original.map { try Self.path($0, under: credentials.endpoint) }
        return try await locked { journal in
            try refreshPaths(&journal, lookup: lookup)
            return journal.rules.requiresVerification(destinationPath) || (originalPath.map(journal.rules.requiresVerification) ?? false)
        }
    }

    /// A restored collection can acquire a new Finder identity. Bind descendant rules to
    /// the current move's identity before it commits, so both success and failure keep them covered.
    func trackFolderMove(from url: URL, item: String, lookup: Lookup) async throws {
        guard try saved()?.folders.isEmpty == false else { return }
        let path = try Self.path(url, under: credentials.endpoint)
        try await locked { journal in
            try refreshPaths(&journal, lookup: lookup)
            var changed = false
            for i in journal.folders.indices where journal.folders[i].path.starts(with: path) {
                if journal.folders[i].item == item { continue }
                // Keep a more precise existing identity when the selected folder is an ancestor.
                if journal.folders[i].anchorSuffix == nil, try lookup(journal.folders[i].item) != nil { continue }
                let suffix = Array(journal.folders[i].path.dropFirst(path.count))
                journal.folders[i].item = item
                journal.folders[i].anchorSuffix = suffix.isEmpty ? nil : suffix
                changed = true
            }
            if changed { try save(journal) }
        }
    }

    func unprotect(_ id: UUID) async throws {
        try await locked { journal in
            try authorize()
            journal.folders.removeAll { $0.id == id }
            try save(journal)
        }
    }

    private func vault(_ journal: Journal) throws -> URL {
        let prefix = "MochiMount-回收区-"
        guard journal.vault.hasPrefix(prefix), UUID(uuidString: String(journal.vault.dropFirst(prefix.count))) != nil else { throw Failure.storage }
        return try DAVFiles.safeChildURL(endpoint: credentials.endpoint, directory: credentials.endpoint, name: journal.vault)
    }
    private func markerName(_ journal: Journal) -> String { "MochiMount-owner-" + journal.marker.uuidString.lowercased() }
    private func hasMarker(_ journal: Journal) async throws -> Bool {
        let marker = try DAVFiles.safeChildURL(endpoint: credentials.endpoint, directory: vault(journal), name: markerName(journal))
        return try await DAVFiles.metadata(at: marker, credentials: credentials)?.isDirectory == true
    }
    private func ensureVault(_ journal: inout Journal) async throws {
        if journal.owned {
            guard try await hasMarker(journal) else { throw Failure.displaced }
            return
        }
        // Save both random IDs before MKCOL. A crash before marking a new collection can
        // leave an empty folder, but the next run can never adopt somebody else's directory.
        for _ in 0..<3 {
            let dir = try vault(journal)
            if try await DAVFiles.metadata(at: dir, credentials: credentials) != nil {
                if try await hasMarker(journal) {
                    journal.owned = true
                    try save(journal)
                    return
                }
                journal.vault = Journal().vault
                try save(journal)
                continue
            }
            try save(journal)
            try authorize()
            try await DAVFiles.createFolder(endpoint: credentials.endpoint, username: credentials.username, password: credentials.password,
                                            directory: credentials.endpoint, name: journal.vault)
            try authorize()
            try await DAVFiles.createFolder(endpoint: credentials.endpoint, username: credentials.username, password: credentials.password,
                                            directory: dir, name: markerName(journal))
            guard try await hasMarker(journal) else { throw Failure.displaced }
            journal.owned = true
            try save(journal)
            return
        }
        throw Failure.displaced
    }
    private func slot(_ r: Receipt, in journal: Journal) throws -> URL {
        try DAVFiles.safeChildURL(endpoint: credentials.endpoint, directory: vault(journal), name: r.slot)
    }

    /// Name, type and contents of every descendant participate, including empty folders.
    /// A DAV MOVE may give the destination different timestamps and validators.
    private func proof(_ entry: DAVEntry) async throws -> Data {
        if !entry.isDirectory { return try await ProviderDAVWrites.fingerprint(entry, credentials) }
        var digest = SHA256()
        let children = try await ProviderDAVWrites.childrenForMutation(entry, credentials)
        for child in children.sorted(by: { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }) {
            try Task.checkCancellation()
            digest.update(data: Data(child.name.utf8))
            digest.update(data: Data([0, child.isDirectory ? 1 : 0]))
            digest.update(data: try await proof(child))
        }
        return Data(digest.finalize())
    }

    private func matches(_ entry: DAVEntry, _ receipt: Receipt) async throws -> Bool {
        guard entry.isDirectory == receipt.source.isDirectory, entry.size == receipt.source.size else { return false }
        return try await proof(entry) == receipt.proof
    }

    private func validateSource(_ current: DAVEntry, original: DAVEntry, proof digest: Data) async throws {
        if ProviderDAVWrites.sameVersion(current, original) { return }
        // Some collection validators change between two consecutive PROPFINDs, including
        // on 123 after restoring a child. Independently verify the entire representation.
        guard current.isDirectory == original.isDirectory, current.size == original.size,
              try await proof(current) == digest else { throw ProviderWriteError.versionChanged }
    }

    // A retry for an already archived Finder identity only acknowledges that earlier request.
    // This keeps a replacement created under the original name safe.
    func routeDelete(_ entry: DAVEntry, key: String, recursive: Bool, lookup: Lookup,
                     ordinary: () async throws -> Void) async throws {
        try guardUserPath(entry.url)
        let path = try Self.path(entry.url, under: credentials.endpoint)
        guard !path.isEmpty else { throw DAVFileError.invalidPath }
        let protected = try await locked { journal in
            try refreshPaths(&journal, lookup: lookup)
            if journal.owned && path.first == journal.vault { throw Failure.reserved }
            let prior = journal.receipts.firstIndex { $0.key == key && $0.path == path }
            guard prior != nil || journal.rules.protects(path, directory: entry.isDirectory) else { return false }
            if let prior, journal.receipts[prior].phase != .moving { return true }
            if prior == nil && entry.isDirectory && !recursive { try await requireEmpty(entry) }
            try await ensureVault(&journal)
            let i: Int
            if let prior { i = prior }
            else {
                let digest = try await proof(entry)
                let latest = try await ProviderDAVWrites.require(entry.url, credentials)
                try await validateSource(latest, original: entry, proof: digest)
                journal.receipts.append(Receipt(key: key, path: path, source: entry, proof: digest, deleted: Date()))
                i = journal.receipts.count - 1
                try save(journal)
            }
            let receipt = journal.receipts[i]
            let target = try slot(receipt, in: journal)
            let movingNow = try await DAVFiles.metadata(at: target, credentials: credentials) == nil
            if movingNow {
                if entry.isDirectory && !recursive { try await requireEmpty(entry) }
                let current = try await ProviderDAVWrites.require(entry.url, credentials)
                try await validateSource(current, original: receipt.source, proof: receipt.proof)
                try Task.checkCancellation()
                try authorize()
                try await DAVFiles.move(current, to: target, credentials: credentials)
            }
            let archived = try await ProviderDAVWrites.require(target, credentials)
            do {
                guard try await matches(archived, receipt) else { throw ProviderWriteError.versionChanged }
                if archived.isDirectory && !recursive { try await requireEmpty(archived) }
            } catch {
                // Only roll back a MOVE we just performed. Never substitute an unknown object
                // from a previously interrupted operation, or overwrite a concurrent writer.
                guard movingNow else { throw error }
                try authorize()
                try await DAVFiles.move(archived, to: entry.url, credentials: credentials)
                journal.receipts.remove(at: i)
                try save(journal)
                throw error
            }
            guard try await DAVFiles.metadata(at: entry.url, credentials: credentials) == nil else { throw Failure.retry }
            journal.receipts[i].phase = .saved
            try save(journal)
            return true
        }
        if !protected { try await ordinary() }
    }

    private func requireEmpty(_ entry: DAVEntry) async throws {
        let children = try await ProviderDAVWrites.childrenForMutation(entry, credentials)
        guard children.isEmpty else { throw ProviderWriteError.directoryNotEmpty }
    }

    // Reconcile observations only. A history refresh must never initiate a cloud mutation.
    private func reconcile(_ receipt: inout Receipt, journal: Journal) async throws -> Bool {
        guard try await hasMarker(journal) else { throw Failure.displaced }
        let archived = try await DAVFiles.metadata(at: slot(receipt, in: journal), credentials: credentials)
        if let archived {
            guard try await matches(archived, receipt) else { throw Failure.changed }
            receipt.phase = .saved
            return true
        }
        guard receipt.phase == .restoring else { throw Failure.retry }
        guard let source = try await DAVFiles.metadata(at: receipt.source.url, credentials: credentials),
              try await matches(source, receipt) else { throw Failure.retry }
        return false
    }

    func acknowledgeMissing(_ key: String) async throws {
        try await locked { journal in
            guard let i = journal.receipts.firstIndex(where: { $0.key == key && $0.phase == .moving }) else { return }
            var receipt = journal.receipts[i]
            guard try await reconcile(&receipt, journal: journal), receipt.phase == .saved else { throw Failure.retry }
            journal.receipts[i] = receipt
            try save(journal)
        }
    }

    func snapshot(rulesOnly: Bool = false, lookup: Lookup = { _ in nil }, at now: Date = Date()) async throws -> FinderTrashSnapshot {
        try await locked { journal in
            try refreshPaths(&journal, lookup: lookup)
            if rulesOnly { return journal.rules }
            var items: [FinderTrashItem] = []
            for var r in journal.receipts {
                var detail: String?
                if r.phase == .changed { detail = Failure.changed.localizedDescription }
                else if r.phase == .moving || r.phase == .restoring {
                    var retained: Bool?
                    do { retained = try await reconcile(&r, journal: journal) }
                    catch { detail = error.localizedDescription }
                    if let retained {
                        journal.receipts.removeAll { $0.id == r.id }
                        if retained { journal.receipts.append(r) }
                        try save(journal)
                        if !retained { continue }
                    }
                }
                if detail != nil { detail = (detail ?? "") + " 云端目录：" + journal.vault }
                if r.expires <= now, detail == nil {
                    if r.phase == .awaitingDeletion { detail = "已请求清理，正在等待云端确认。不会重复删除。" }
                    else if let error = r.lastCleanupError { detail = "上次清理未完成。\(error) 将在后续维护时重试。" }
                    else { detail = "已到期，等待云端清理。" }
                }
                items.append(.init(id: r.id, path: r.path, directory: r.source.isDirectory, deleted: r.deleted, expires: r.expires,
                                   ready: r.phase == .saved && r.expires > now, detail: detail, bytes: r.source.size))
            }
            return FinderTrashSnapshot(folders: journal.folders.sorted { $0.path.joined(separator: "/") < $1.path.joined(separator: "/") },
                                       items: items.sorted { $0.deleted > $1.deleted }, reservedDirectory: journal.owned ? journal.vault : nil)
        }
    }

    func restore(_ id: UUID, at now: Date = Date()) async throws -> [String] {
        try await locked { journal in
            guard let i = journal.receipts.firstIndex(where: { $0.id == id }) else { throw Failure.noEntry }
            let r = journal.receipts[i]
            guard r.expires > now, r.phase == .saved || r.phase == .restoring else { throw Failure.expired }
            guard try await hasMarker(journal) else { throw Failure.displaced }
            try guardUserPath(r.source.url)
            let target = try slot(r, in: journal)
            let archived = try await DAVFiles.metadata(at: target, credentials: credentials)
            let occupied = try await DAVFiles.metadata(at: r.source.url, credentials: credentials)
            if let occupied {
                if r.phase == .restoring, archived == nil, try await matches(occupied, r) {
                    journal.receipts.remove(at: i)
                    try save(journal)
                    return r.path
                }
                throw Failure.occupied
            }
            guard let archived, try await matches(archived, r) else { throw Failure.changed }
            guard try await DAVFiles.metadata(at: r.source.url.deletingLastPathComponent(), credentials: credentials)?.isDirectory == true else {
                throw Failure.parent
            }
            journal.receipts[i].phase = .restoring
            try save(journal)
            try Task.checkCancellation()
            try authorize()
            try await DAVFiles.move(archived, to: r.source.url, credentials: credentials)
            let restored = try await ProviderDAVWrites.require(r.source.url, credentials)
            guard try await matches(restored, r),
                  try await DAVFiles.metadata(at: target, credentials: credentials) == nil else { throw Failure.retry }
            journal.receipts.remove(at: i)
            try save(journal)
            return r.path
        }
    }

    private func expirySlot(_ r: Receipt, _ journal: Journal) throws -> URL {
        try DAVFiles.safeChildURL(endpoint: credentials.endpoint, directory: vault(journal), name: "expiry-" + r.id.uuidString.lowercased())
    }

    // Expiry has its own single worker. Hold the shared journal lock only for short state
    // transitions, never for reading the file tree or waiting for a network request.
    func prune(at now: Date = Date(), maxItems: Int = 24) async throws {
        guard maxItems > 0, let journal = try saved(), journal.owned else { return }
        let fd = open(directory.appendingPathComponent("prune.lock").path,
                      O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Failure.storage }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK { return }
            throw Failure.storage
        }
        let expired = journal.receipts.filter {
            $0.expires <= now && ($0.phase == .saved || $0.phase == .purging || $0.phase == .awaitingDeletion)
        }.sorted { ($0.lastCleanupAttempt ?? .distantPast) < ($1.lastCleanupAttempt ?? .distantPast) }
        for item in expired.prefix(maxItems) {
            try Task.checkCancellation()
            // Read again inside the lock. A restore could have completed after the initial scan.
            let candidate: Receipt? = try await locked { current in
                guard current.marker == journal.marker, current.vault == journal.vault, current.owned,
                      let i = current.receipts.firstIndex(where: { $0.id == item.id }),
                      current.receipts[i].phase == item.phase else { return nil }
                current.receipts[i].lastCleanupAttempt = now
                current.receipts[i].lastCleanupError = nil
                try save(current)
                return current.receipts[i]
            }
            guard let candidate else { continue }
            do {
                try await expire(candidate, journal)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try await updateExpiry(candidate) {
                    if case Failure.changed = error { $0.phase = .changed }
                    else { $0.lastCleanupError = String(error.localizedDescription.prefix(256)) }
                }
            }
        }
    }

    private func updateExpiry(_ r: Receipt, _ change: (inout Receipt) -> Void) async throws {
        try await locked { journal in
            guard let i = journal.receipts.firstIndex(where: { $0.id == r.id }) else { throw Failure.noEntry }
            change(&journal.receipts[i])
            try save(journal)
        }
    }

    private func expire(_ r: Receipt, _ journal: Journal) async throws {
        guard try await hasMarker(journal) else { throw Failure.displaced }
        let source = try slot(r, in: journal)
        let target = try expirySlot(r, journal)
        let archived = try await DAVFiles.metadata(at: source, credentials: credentials)
        var parked = try await DAVFiles.metadata(at: target, credentials: credentials)
        if r.phase == .awaitingDeletion {
            // The last DELETE may have succeeded even if the connection was lost.
            // A new object at the same address must never be deleted on a retry.
            guard archived == nil, parked == nil else { return }
        } else if let archived {
            guard parked == nil, try await matches(archived, r) else { throw Failure.changed }
            try await updateExpiry(r) { $0.phase = .purging }
            try Task.checkCancellation()
            try authorize()
            try await DAVFiles.move(archived, to: target, credentials: credentials)
            parked = try await ProviderDAVWrites.require(target, credentials)
        } else if parked != nil && r.phase != .purging { throw Failure.changed }
        if let parked {
            guard try await matches(parked, r) else { throw Failure.changed }
            try Task.checkCancellation()
            guard try await hasMarker(journal) else { throw Failure.displaced }
            try authorize()
            try await updateExpiry(r) { $0.phase = .awaitingDeletion }
            do {
                try authorize()
                try await DAVFiles.delete(endpoint: credentials.endpoint, username: credentials.username,
                                          password: credentials.password, entry: parked)
            } catch DAVFileError.pendingDelete {
                return
            } catch DAVProbeError.network {
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try await updateExpiry(r) { $0.phase = .purging }
                throw error
            }
        }
        try await locked { current in
            current.receipts.removeAll { $0.id == r.id }
            try save(current)
        }
    }
}
