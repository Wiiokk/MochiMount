import CryptoKit
import Darwin
import Foundation

/// The journal is private to the extension. Its directory includes the DAV login and domain.
struct ProtectedTrash {
    enum Failure: LocalizedError {
        case safety, pendingTreeReview, foreign, invalidReview
        case busy, reserved, displaced, retry, changed, expired, noEntry, parent, occupied, storage, invalidBackup, incompatible, tooLarge
        var errorDescription: String? {
            switch self {
            case .safety: return tr("访达写入已暂停。请在 MochiMount 的“最近删除”中复核异常操作，原件仍保留。")
            case .pendingTreeReview: return tr("另一个文件夹的删除仍待复核。当前文件夹已保留，其他同步可以继续。请先在“最近删除”中查看保护记录。")
            case .foreign: return tr("导入的副本由原 Mac 管理，请在原 Mac 调整期限或锁定状态。")
            case .invalidReview: return tr("待复核的操作已变更，请刷新后重新确认。")
            case .invalidBackup: return tr("恢复记录无效，或与当前账号和授权目录不匹配。")
            case .incompatible: return tr("这台 Mac 已在使用其他恢复区。为保留两边的记录，未合并。")
            case .tooLarge: return tr("记录量超过导入上限。请先处理已到期的项目。")
            case .busy: return tr("删除保护正在处理另一项操作，请稍后重试。")
            case .reserved: return tr("这是 MochiMount 的恢复目录，请在“最近删除”中恢复文件。")
            case .displaced: return tr("云端恢复目录缺少本机的归属标记。请在应用文件浏览器核对该目录，现有内容已保留。")
            case .retry: return tr("云端尚未确认这次移动。请刷新“最近删除”后重试。")
            case .changed: return tr("恢复副本已发生变化。云端内容已保留，请在应用文件浏览器中核对恢复目录。")
            case .expired: return tr("已超过恢复期限。")
            case .noEntry: return tr("这条删除记录已处理。")
            case .parent: return tr("原目录已移除。请先重建原目录，再点按恢复。")
            case .occupied: return tr("原位置已有同名项目。请先移走或改名，再重试恢复。")
            case .storage: return tr("无法读取或保存本机删除保护记录。")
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
        var versionRule: UUID?
        var deadline: Date?
        var restoredTo: [String]?
        var storedTag: String?
        var storedBytes: Int64?
        var lockedVersion: Bool?
        var managedElsewhere: Bool?
        var unlockedAt: Date?
        var expires: Date {
            if versionRule != nil, lockedVersion == true { return .distantFuture }
            return deadline ?? deleted.addingTimeInterval(TimeInterval(FinderTrashSnapshot.days) * 86400)
        }
        var canExtend: Bool {
            versionRule == nil && phase == .saved && managedElsewhere != true &&
                expires.addingTimeInterval(7 * 86400) <= deleted.addingTimeInterval(91 * 86400)
        }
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
    private let deletionProgress: Progress?
    private var file: URL { directory.appendingPathComponent("journal.json") }

    init(_ c: DAVAccessCredentials, base: URL? = nil, deletionProgress: Progress? = nil,
         authorize: @escaping @Sendable () throws -> Void = {}) {
        credentials = c
        self.deletionProgress = deletionProgress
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
    /// This file is separate from the transaction journal. A short local lock protects
    /// simultaneous Finder callbacks without waiting on a network operation.
    private struct SafetyState: Codable {
        struct Count: Codable {
            let event: FinderSafetyHold.Event
            let time: Date
            let key: Data
        }
        struct Approval: Codable {
            let event: FinderSafetyHold.Event
            let key: Data
            let until: Date
        }
        var hold: FinderSafetyHold?
        var pendingKey: Data?
        var approval: Approval?
        var events: [Count] = []
    }
    private var safetyFile: URL { directory.appendingPathComponent("safety.json") }
    /// Status polling must not reconcile the trash, take its writer lock,
    /// or update any folder protection rules as a side effect.
    func currentHold() throws -> FinderSafetyHold? { try riskState().hold }

    private func riskState() throws -> SafetyState {
        do { return try JSONDecoder().decode(SafetyState.self, from: Data(contentsOf: safetyFile)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return SafetyState() }
        catch { throw Failure.storage }
    }

    private func updateRisk(_ change: (inout SafetyState) throws -> Void) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(directory.appendingPathComponent("safety.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Failure.storage }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw Failure.busy }
        var state = try riskState()
        try change(&state)
        try JSONEncoder().encode(state).write(to: safetyFile, options: .atomic)
    }

    func requireSafeWrite() throws {
        if try riskState().hold?.pausesAllWrites == true { throw Failure.safety }
    }

    // A refused directory removal is local to that path. Never feed it back
    // to Finder as a retryable network error, or pause unrelated uploads.
    func blocksRemoval(_ url: URL) throws -> Bool {
        guard let held = try riskState().hold, held.event == .tree else { return false }
        let path = try Self.path(url, under: credentials.endpoint)
        return path.starts(with: held.path) || held.path.starts(with: path)
    }

    func checkRisk(_ event: FinderSafetyHold.Event, url: URL, count: Int = 1,
                   version: String? = nil, at now: Date = Date()) throws {
        try authorize()
        let path = try Self.path(url, under: credentials.endpoint)
        guard !path.isEmpty || event == .pause else { throw DAVFileError.invalidPath }
        var blocked = false
        try updateRisk { state in
            if let hold = state.hold {
                if event == .tree && hold.event == .tree &&
                    !path.starts(with: hold.path) && !hold.path.starts(with: path) {
                    throw Failure.pendingTreeReview
                }
                if hold.pausesAllWrites || event == .tree ||
                    (event == .remove && (path.starts(with: hold.path) || hold.path.starts(with: path))) {
                    throw Failure.safety
                }
            }
            let identity = path.joined(separator: "/") + "\u{0}" + (version ?? "") + "\u{0}" + String(count)
            let key = Data(SHA256.hash(data: Data(identity.utf8)))
            if let once = state.approval, once.event == event, once.key == key,
               now <= once.until && once.until.timeIntervalSince(now) <= 60 {
                state.approval = nil
                return
            }
            state.events.removeAll { $0.time < now.addingTimeInterval(-60) || $0.time > now }
            let limit: Int
            switch event {
            case .remove, .overwrite: limit = 30
            case .suffix: limit = 8
            case .pause, .empty, .tree: limit = 1
            }
            let token = Data(SHA256.hash(data: Data(path.joined(separator: "/").utf8)))
            let seen = state.events.filter { $0.event == event }
            if seen.contains(where: { $0.key == token }) { return }
            if seen.count + 1 < limit {
                state.events.append(.init(event: event, time: now, key: token))
                return
            }
            state.hold = FinderSafetyHold(id: UUID(), date: now, event: event, path: path,
                                          count: event == .tree ? count : seen.count + 1)
            state.pendingKey = key
            state.approval = nil
            blocked = event != .pause
        }
        if blocked { throw Failure.safety }
    }

    func resumeWrites(_ id: UUID, allowOnce: Bool, at now: Date = Date()) throws {
        try authorize()
        try updateRisk { state in
            guard let hold = state.hold, hold.id == id, let key = state.pendingKey else { throw Failure.invalidReview }
            state = SafetyState()
            if allowOnce, hold.singleException {
                state.approval = .init(event: hold.event, key: key, until: now.addingTimeInterval(60))
            }
        }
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

    func ownedVaultName() throws -> String? {
        guard let journal = try saved(), journal.owned else { return nil }
        return journal.vault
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
                enhancedVerification: previous.contains { $0.enhancedVerification == true },
                history: previous.compactMap(\.history).first))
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

    private var progressFile: URL { directory.appendingPathComponent("progress.json") }
    func recentProgress() -> FinderTrashProgress? {
        guard let data = try? Data(contentsOf: progressFile),
              let progress = try? JSONDecoder().decode(FinderTrashProgress.self, from: data),
              Date().timeIntervalSince(progress.updated) < 5 else { return nil }
        return progress
    }
    private func hash(_ entry: DAVEntry, counting bytes: inout Int64?) async throws -> Data {
        let file = progressFile
        let fingerprint = try await ProviderDAVWrites.fingerprint(entry, credentials) { read, expected in
            if let progress = deletionProgress {
                let stage = progress.completedUnitCount >= progress.totalUnitCount / 2 ? tr("校验恢复副本") : tr("核对原件")
                progress.localizedAdditionalDescription = stage + tr(" · ") + ByteCountFormatter.string(fromByteCount: read, countStyle: .file)
                if progress.totalUnitCount == 1000, let expected, expected > 0 {
                    let position: Int64 = progress.completedUnitCount >= 500 ? 500 : 0
                    let fraction = min(1, Double(read) / Double(expected))
                    progress.completedUnitCount = max(progress.completedUnitCount, position + Int64(fraction * 475))
                }
            }
            guard read >= 1_048_576, read != expected else { return }
            let event = FinderTrashProgress(updated: Date(), name: entry.name, read: read, total: expected)
            if let data = try? JSONEncoder().encode(event) { try? data.write(to: file, options: .atomic) }
        }
        if let known = bytes, let size = entry.size, size >= 0, known <= Int64.max - size { bytes = known + size }
        else { bytes = nil }
        return fingerprint
    }

    /// Name, type and contents of every descendant participate, including empty folders.
    /// A DAV MOVE may give the destination different timestamps and validators.
    private func proof(_ entry: DAVEntry) async throws -> Data {
        var bytes: Int64? = 0
        return try await proof(entry, counting: &bytes)
    }

    private func proof(_ entry: DAVEntry, counting bytes: inout Int64?) async throws -> Data {
        if !entry.isDirectory { return try await hash(entry, counting: &bytes) }
        var digest = SHA256()
        let children = try await ProviderDAVWrites.childrenForMutation(entry, credentials)
        for child in children.sorted(by: { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }) {
            try Task.checkCancellation()
            digest.update(data: Data(child.name.utf8))
            digest.update(data: Data([0, child.isDirectory ? 1 : 0]))
            digest.update(data: try await proof(child, counting: &bytes))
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

    /// 123 may still serve the pre-MOVE listing briefly after the destination already
    /// verifies. Recheck only the old URL. No absent result is inferred from a network error.
    private func confirmRemoval(_ source: URL) async throws {
        for delay in [0, 250, 500, 1_000, 2_000, 3_000] {
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            try Task.checkCancellation()
            if try await DAVFiles.metadata(at: source, credentials: credentials) == nil { return }
        }
        throw Failure.retry
    }

    // A retry for an already archived Finder identity only acknowledges that earlier request.
    // This keeps a replacement created under the original name safe.
    func routeDelete(_ entry: DAVEntry, key: String, recursive: Bool, lookup: Lookup,
                     ordinary: () async throws -> Void) async throws {
        try guardUserPath(entry.url)
        let path = try Self.path(entry.url, under: credentials.endpoint)
        guard !path.isEmpty else { throw DAVFileError.invalidPath }
        if try blocksRemoval(entry.url) { throw Failure.safety }
        if entry.isDirectory && recursive {
            let size = try await ProviderDAVWrites.childrenForMutation(entry, credentials).count
            if size >= 30 { try checkRisk(.tree, url: entry.url, count: size, version: entry.etag) }
        }
        try checkRisk(.remove, url: entry.url)
        let protected = try await locked { journal in
            try refreshPaths(&journal, lookup: lookup)
            if journal.owned && path.first == journal.vault { throw Failure.reserved }
            let prior = journal.receipts.firstIndex { $0.key == key && $0.path == path }
            guard prior != nil || journal.rules.protects(path, directory: entry.isDirectory) else { return false }
            if let prior, journal.receipts[prior].phase != .moving { return true }
            if prior == nil && entry.isDirectory && !recursive { try await requireEmpty(entry) }
            deletionProgress?.localizedDescription = tr("正在保护删除的项目")
            deletionProgress?.totalUnitCount = entry.isDirectory ? 2 : 1000
            try await ensureVault(&journal)
            let i: Int
            if let prior { i = prior }
            else {
                var bytes: Int64? = 0
                let digest = try await proof(entry, counting: &bytes)
                let latest = try await ProviderDAVWrites.require(entry.url, credentials)
                try await validateSource(latest, original: entry, proof: digest)
                journal.receipts.append(Receipt(key: key, path: path, source: entry, proof: digest, deleted: Date(), storedBytes: bytes))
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
                try requireSafeWrite()
                try await DAVFiles.move(current, to: target, credentials: credentials)
            }
            let archived = try await ProviderDAVWrites.require(target, credentials)
            deletionProgress?.completedUnitCount = entry.isDirectory ? 1 : 500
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
            try await confirmRemoval(entry.url)
            journal.receipts[i].phase = .saved
            journal.receipts[i].storedTag = DAVContentRequest.strongTag(archived.etag)
            try save(journal)
            return true
        }
        if !protected { try requireSafeWrite(); try await ordinary() }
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
        let destination = try url(receipt.restoredTo ?? receipt.path)
        guard let source = try await DAVFiles.metadata(at: destination, credentials: credentials),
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

    func snapshot(rulesOnly: Bool = false, summary: Bool = false, lookup: Lookup = { _ in nil }, at now: Date = Date()) async throws -> FinderTrashSnapshot {
        try await locked { journal in
            try refreshPaths(&journal, lookup: lookup)
            let hold = try riskState().hold
            if rulesOnly {
                var rules = journal.rules
                rules.safetyHold = hold
                return rules
            }
            var items: [FinderTrashItem] = []
            for var r in journal.receipts {
                var detail: String?
                if r.phase == .changed { detail = Failure.changed.localizedDescription }
                else if !summary && (r.phase == .moving || r.phase == .restoring) {
                    var retained: Bool?
                    do { retained = try await reconcile(&r, journal: journal) }
                    catch { detail = error.localizedDescription }
                    if let retained {
                        journal.receipts.removeAll { $0.id == r.id }
                        if retained { journal.receipts.append(r) }
                        else if let path = r.restoredTo { try inheritRules(r, at: path, in: &journal) }
                        try save(journal)
                        if !retained { continue }
                    }
                }
                if detail != nil { detail = (detail ?? "") + tr(" 云端目录：") + journal.vault }
                if r.expires <= now, detail == nil {
                    if r.managedElsewhere == true { detail = tr("副本已到期，清理由原 Mac 管理。") }
                    else if r.phase == .awaitingDeletion { detail = tr("已请求清理，正在等待云端确认。不会重复删除。") }
                    else if let error = r.lastCleanupError { detail = tr("上次清理未完成。\(error) 将在后续维护时重试。") }
                    else { detail = tr("已到期，等待云端清理。") }
                }
                items.append(.init(id: r.id, path: r.path, directory: r.source.isDirectory, deleted: r.deleted, expires: r.expires,
                                   ready: r.phase == .saved && r.expires > now, detail: detail, bytes: r.storedBytes ?? (r.source.isDirectory ? nil : r.source.size),
                                   isVersion: r.versionRule != nil, canExtend: r.canExtend && r.expires > now,
                                   lockedVersion: r.lockedVersion, managedElsewhere: r.managedElsewhere, digest: r.proof))
            }
            return FinderTrashSnapshot(folders: journal.folders.sorted { $0.path.joined(separator: "/") < $1.path.joined(separator: "/") },
                                       items: items.sorted { $0.deleted > $1.deleted }, reservedDirectory: journal.owned ? journal.vault : nil, safetyHold: hold)
        }
    }

    private func url(_ components: [String]) throws -> URL {
        guard components.count <= 512 else { throw DAVFileError.invalidPath }
        return try components.reduce(credentials.endpoint) { directory, name in
            try DAVFiles.safeChildURL(endpoint: credentials.endpoint, directory: directory, name: name)
        }
    }

    func setHistory(_ id: UUID, policy: FinderVersionPolicy?) async throws {
        try await locked { journal in
            try authorize()
            guard policy?.valid != false, let i = journal.folders.firstIndex(where: { $0.id == id }) else { throw Failure.noEntry }
            journal.folders[i].history = policy
            try save(journal)
        }
    }

    /// Keep the first pre-edit version in a five-minute autosave burst. Quotas are soft:
    /// always retain the newest recoverable version, even when one file exceeds the budget.
    private func enforceLimits(_ journal: inout Journal, rule: UUID, policy: FinderVersionPolicy, now: Date) {
        var counts: [[String]: Int] = [:]
        var budget = Int64(policy.limitGiB) * 1_073_741_824
        let eligible = journal.receipts.indices.filter {
            let row = journal.receipts[$0]
            return row.phase == .saved && row.versionRule == rule && row.expires > now && row.lockedVersion != true && row.managedElsewhere != true
        }.sorted { journal.receipts[$0].deleted > journal.receipts[$1].deleted }
        for i in eligible {
            let row = journal.receipts[i]
            let bytes = max(row.source.size ?? 0, 0)
            if counts[row.path, default: 0] >= policy.count || (i != eligible.first && bytes > budget) {
                journal.receipts[i].deadline = now
            } else {
                counts[row.path, default: 0] += 1
                budget = max(0, budget - bytes)
            }
        }
    }

    /// Only a replacement's random, same-directory recovery slot can be archived here.
    /// Returning false authorizes conventional cleanup, so a failed archive must throw.
    func archiveVersion(original: URL, parked: URL, proof digest: Data, at now: Date = Date(),
                        lookup: Lookup = { _ in nil }) async throws -> Bool {
        guard try saved()?.folders.contains(where: { $0.history != nil }) == true else { return false }
        let path = try Self.path(original, under: credentials.endpoint)
        let backupPath = try Self.path(parked, under: credentials.endpoint)
        let prefix = "MochiMount-Recovery-"
        guard let name = path.last, path.dropLast() == backupPath.dropLast(), original != parked,
              parked.lastPathComponent.hasPrefix(prefix), UUID(uuidString: String(parked.lastPathComponent.dropFirst(prefix.count))) != nil,
              digest.count == 32 else { throw DAVFileError.invalidPath }
        return try await locked { journal in
            try refreshPaths(&journal, lookup: lookup)
            guard let folder = journal.rules.versionRule(for: path), let policy = folder.history else { return false }
            guard path.first != journal.vault else { throw Failure.reserved }
            try authorize()
            if let latest = journal.receipts.last(where: {
                $0.versionRule == folder.id && $0.path == path && $0.phase == .saved &&
                $0.managedElsewhere != true && $0.expires > now
            }),
               now >= latest.deleted, now.timeIntervalSince(latest.deleted) < 300, try await hasMarker(journal),
               let prior = try await DAVFiles.metadata(at: slot(latest, in: journal), credentials: credentials) {
                // Never coalesce into a missing or externally altered archive.
                if trustedArchive(prior, receipt: latest) { return false }
                if try await matches(prior, latest) { return false }
            }
            try await ensureVault(&journal)
            let entry = try await ProviderDAVWrites.require(parked, credentials)
            guard !entry.isDirectory, let bytes = entry.size, bytes >= 0,
                  try await proof(entry) == digest else { throw Failure.changed }
            let source = DAVEntry(url: original, name: name, isDirectory: false, size: bytes,
                                  createdAt: entry.createdAt, modifiedAt: entry.modifiedAt, etag: nil)
            let record = Receipt(key: "version-" + UUID().uuidString, path: path, source: source, proof: digest,
                                 deleted: now, versionRule: folder.id, deadline: now.addingTimeInterval(Double(policy.days) * 86400))
            let target = try slot(record, in: journal)
            let i = journal.receipts.count
            journal.receipts.append(record)
            try save(journal)
            try authorize()
            try await DAVFiles.move(entry, to: target, credentials: credentials)
            let archived = try await ProviderDAVWrites.require(target, credentials)
            guard try await matches(archived, record) else { throw Failure.changed }
            journal.receipts[i].storedTag = DAVContentRequest.strongTag(archived.etag)
            journal.receipts[i].phase = .saved
            enforceLimits(&journal, rule: folder.id, policy: policy, now: now)
            try save(journal)
            return true
        }
    }

    func preview(_ id: UUID, at now: Date = Date()) async throws -> (URL, Data) {
        try await locked { journal in
            guard let row = journal.receipts.first(where: { $0.id == id }), !row.source.isDirectory,
                  row.phase == .saved, row.expires > now else { throw Failure.noEntry }
            guard try await hasMarker(journal) else { throw Failure.displaced }
            return (try slot(row, in: journal), row.proof)
        }
    }

    func extend(_ id: UUID, at now: Date = Date()) async throws {
        try await locked { journal in
            try authorize()
            guard let i = journal.receipts.firstIndex(where: { $0.id == id }) else { throw Failure.noEntry }
            let item = journal.receipts[i]
            guard item.managedElsewhere != true else { throw Failure.foreign }
            guard item.canExtend, item.expires > now else { throw Failure.expired }
            journal.receipts[i].deadline = item.expires.addingTimeInterval(7 * 86400)
            try save(journal)
        }
    }

    // Restoring a folder elsewhere assigns a new Finder identity. Copy rules by path,
    // retaining the original rules in case the old directory has been recreated.
    private func inheritRules(_ receipt: Receipt, at destination: [String], in journal: inout Journal) throws {
        guard receipt.source.isDirectory, destination != receipt.path else { return }
        var rules = journal.folders.filter { $0.path.starts(with: receipt.path) }
        if !rules.contains(where: { $0.path == receipt.path }),
           journal.folders.contains(where: { receipt.path.starts(with: $0.path) }) {
            rules.append(.init(id: UUID(), item: UUID().uuidString, path: receipt.path,
                enhancedVerification: journal.rules.requiresVerification(receipt.path),
                history: journal.rules.versionRule(for: receipt.path)?.history))
        }
        for var rule in rules {
            let source = rule.path
            rule.path = destination + source.dropFirst(receipt.path.count)
            rule.enhancedVerification = journal.rules.requiresVerification(source)
            rule.history = journal.rules.versionRule(for: source)?.history
            if let i = journal.folders.firstIndex(where: { $0.path == rule.path }) {
                if rule.enhancedVerification == true { journal.folders[i].enhancedVerification = true }
                if journal.folders[i].history == nil { journal.folders[i].history = rule.history }
            } else {
                try merge([rule], into: &journal)
            }
        }
    }

    func lockVersion(_ id: UUID, locked enabled: Bool, at now: Date = Date()) async throws {
        try await locked { journal in
            try authorize()
            guard let i = journal.receipts.firstIndex(where: { $0.id == id }) else { throw Failure.noEntry }
            let item = journal.receipts[i]
            guard item.managedElsewhere != true else { throw Failure.foreign }
            guard item.phase == .saved, item.versionRule != nil, item.expires > now else { throw Failure.expired }
            guard (item.lockedVersion == true) != enabled else { return }
            journal.receipts[i].lockedVersion = enabled
            if !enabled {
                journal.receipts[i].unlockedAt = now
                journal.receipts[i].deadline = max(item.deadline ?? now, now.addingTimeInterval(7 * 86400))
            }
            try save(journal)
        }
    }

    private func availablePath(_ record: Receipt, parent: [String], rename: Bool) async throws -> [String] {
        let name = record.source.name
        let ext = record.source.isDirectory ? "" : (name as NSString).pathExtension
        var stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        let isVersion = record.versionRule != nil
        for number in (isVersion ? 1 : 0)...100 {
            var leaf = name
            if number > 0 {
                let tag = isVersion ? tr("历史版本") : tr("恢复")
                let suffix = "（" + tag + (number == 1 ? "" : " \(number)") + "）" + (ext.isEmpty ? "" : "." + ext)
                while !stem.isEmpty && (stem + suffix).utf8.count > 245 { stem.removeLast() }
                guard !stem.isEmpty else { throw DAVFileError.invalidName }
                leaf = stem + suffix
            }
            let path = parent + [leaf]
            if try await DAVFiles.metadata(at: url(path), credentials: credentials) == nil { return path }
            if !rename && !isVersion { throw Failure.occupied }
        }
        throw Failure.occupied
    }

    func restore(_ id: UUID, parent: [String]? = nil, rename: Bool = false, at now: Date = Date()) async throws -> [String] {
        try await locked { journal in
            guard let i = journal.receipts.firstIndex(where: { $0.id == id }) else { throw Failure.noEntry }
            let r = journal.receipts[i]
            guard r.lockedVersion != true else { throw Failure.reserved }
            guard r.expires > now, r.phase == .saved || r.phase == .restoring else { throw Failure.expired }
            guard try await hasMarker(journal) else { throw Failure.displaced }
            try guardUserPath(r.source.url)
            let target = try slot(r, in: journal)
            let archived = try await DAVFiles.metadata(at: target, credentials: credentials)
            let path: [String]
            if r.phase == .restoring { path = r.restoredTo ?? r.path }
            else {
                let destination = parent ?? Array(r.path.dropLast())
                guard destination.first != journal.vault else { throw Failure.reserved }
                let directory = try url(destination)
                if !destination.isEmpty, try await DAVFiles.metadata(at: directory, credentials: credentials)?.isDirectory != true {
                    throw Failure.parent
                }
                path = try await availablePath(r, parent: destination, rename: rename)
            }
            let dest = try url(path)
            try guardUserPath(dest)
            if let occupied = try await DAVFiles.metadata(at: dest, credentials: credentials) {
                if r.phase == .restoring, archived == nil, try await matches(occupied, r) {
                    try inheritRules(r, at: path, in: &journal)
                    journal.receipts.remove(at: i)
                    try save(journal)
                    return path
                }
                throw Failure.occupied
            }
            guard let archived, try await matches(archived, r) else { throw Failure.changed }
            journal.receipts[i].phase = .restoring
            journal.receipts[i].restoredTo = path
            try save(journal)
            try Task.checkCancellation()
            try authorize()
            // DAVFiles.move always sets Overwrite:F, even after an empty destination probe.
            try await DAVFiles.move(archived, to: dest, credentials: credentials)
            let restored = try await ProviderDAVWrites.require(dest, credentials)
            guard try await matches(restored, r) else { throw Failure.retry }
            try await confirmRemoval(target)
            try inheritRules(r, at: path, in: &journal)
            journal.receipts.remove(at: i)
            try save(journal)
            return path
        }
    }

    private func expirySlot(_ r: Receipt, _ journal: Journal) throws -> URL {
        try DAVFiles.safeChildURL(endpoint: credentials.endpoint, directory: vault(journal), name: "expiry-" + r.id.uuidString.lowercased())
    }

    // Expiry has its own single worker. Hold the shared journal lock only for short state
    // transitions, never for reading the file tree or waiting for a network request.
    func prune(at now: Date = Date(), maxItems: Int = 24) async throws {
        guard maxItems > 0, let journal = try saved(), journal.owned else { return }
        try requireSafeWrite()
        let fd = open(directory.appendingPathComponent("prune.lock").path,
                      O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Failure.storage }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK { return }
            throw Failure.storage
        }
        let expired = journal.receipts.filter {
            $0.managedElsewhere != true && $0.lockedVersion != true && $0.expires <= now && ($0.phase == .saved || $0.phase == .purging || $0.phase == .awaitingDeletion)
        }.sorted { ($0.lastCleanupAttempt ?? .distantPast) < ($1.lastCleanupAttempt ?? .distantPast) }
        for item in expired.prefix(maxItems) {
            try Task.checkCancellation()
            try requireSafeWrite()
            // Read again inside the lock. A restore could have completed after the initial scan.
            let candidate: Receipt? = try await locked { current in
                guard current.marker == journal.marker, current.vault == journal.vault, current.owned,
                      let i = current.receipts.firstIndex(where: { $0.id == item.id }),
                      current.receipts[i].managedElsewhere != true, current.receipts[i].lockedVersion != true,
                      current.receipts[i].phase == item.phase, current.receipts[i].expires <= now else { return nil }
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

    private func trustedArchive(_ archived: DAVEntry, receipt: Receipt) -> Bool {
        guard !receipt.source.isDirectory, !archived.isDirectory, let size = receipt.source.size,
              size == archived.size, let tag = DAVContentRequest.strongTag(archived.etag) else { return false }
        return tag == receipt.storedTag
    }

    @discardableResult
    private func updateExpiry(_ r: Receipt, _ change: (inout Receipt) -> Void) async throws -> Bool {
        try await locked { journal in
            guard let i = journal.receipts.firstIndex(where: { $0.id == r.id }) else { throw Failure.noEntry }
            // A lock or deadline change during long readback invalidates this worker's claim.
            guard journal.receipts[i].lockedVersion != true, journal.receipts[i].managedElsewhere != true,
                  journal.receipts[i].expires == r.expires else { return false }
            change(&journal.receipts[i])
            try save(journal)
            return true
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
            guard parked == nil else { throw Failure.changed }
            // The archive previously matched SHA-256 at this exact URL. On a strong validator
            // hit, MOVE uses If-Match. We still always rehash the final slot before DELETE.
            if !trustedArchive(archived, receipt: r) {
                guard try await matches(archived, r) else { throw Failure.changed }
            }
            try await locked { current in
                guard let i = current.receipts.firstIndex(where: { $0.id == r.id }),
                      current.receipts[i].expires == r.expires, current.receipts[i].lockedVersion != true,
                      current.receipts[i].managedElsewhere != true,
                      current.receipts[i].phase == r.phase else { throw Failure.busy }
                current.receipts[i].phase = .purging
                try save(current)
            }
            try Task.checkCancellation()
            try authorize()
            try requireSafeWrite()
            try await DAVFiles.move(archived, to: target, credentials: credentials)
            parked = try await ProviderDAVWrites.require(target, credentials)
        } else if parked != nil && r.phase != .purging { throw Failure.changed }
        if let parked {
            guard try await matches(parked, r) else { throw Failure.changed }
            try Task.checkCancellation()
            guard try await hasMarker(journal) else { throw Failure.displaced }
            try authorize()
            guard try await updateExpiry(r, { $0.phase = .awaitingDeletion }) else { return }
            do {
                try authorize()
                try requireSafeWrite()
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

extension ProtectedTrash {
    // Export only portable state. The Mac-specific lock, credential slots and Finder IDs
    // must never be used to authorize a cloud mutation on a different installation.
    private struct Portable: Codable {
        let owner: Data
        let vault: String
        let marker: UUID
        let owned: Bool
        let folders: [FinderTrashFolder]
        let receipts: [Receipt]
    }

    private var owner: Data {
        Data(SHA256.hash(data: Data((credentials.username + "\u{0}" + credentials.endpoint.absoluteString).utf8)))
    }

    func exportJournal() async throws -> Data {
        try await locked { journal in
            let state = Portable(owner: owner, vault: journal.vault, marker: journal.marker, owned: journal.owned,
                                 folders: journal.folders, receipts: journal.receipts.filter { $0.phase == .saved && $0.expires > Date() })
            let data = try JSONEncoder().encode(state)
            guard data.count <= 720 * 1024 else { throw Failure.tooLarge }
            return data
        }
    }

    private func merge(_ folders: [FinderTrashFolder], into journal: inout Journal) throws {
        guard folders.count <= 4096 else { throw Failure.tooLarge }
        var existing = Set(journal.folders.map(\.path))
        for folder in folders {
            guard !folder.path.isEmpty, folder.path.first != journal.vault,
                  folder.history?.valid != false else { throw Failure.invalidBackup }
            _ = try url(folder.path)
            guard existing.insert(folder.path).inserted else { continue }
            journal.folders.append(FinderTrashFolder(id: UUID(), item: UUID().uuidString, path: folder.path,
                                                    enhancedVerification: folder.enhancedVerification, history: folder.history))
        }
    }

    func importRules(_ folders: [FinderTrashFolder]) async throws {
        try await locked { journal in
            try authorize()
            try merge(folders, into: &journal)
            try save(journal)
        }
    }

    func importJournal(_ data: Data) async throws {
        guard data.count <= 720 * 1024, let backup = try? JSONDecoder().decode(Portable.self, from: data),
              backup.owner == owner, backup.owned || backup.receipts.isEmpty else { throw Failure.invalidBackup }
        try await locked { journal in
            try authorize()
            if backup.owned {
                guard !journal.owned || (journal.vault == backup.vault && journal.marker == backup.marker) else {
                    throw Failure.incompatible
                }
                journal.vault = backup.vault
                journal.marker = backup.marker
                guard try await hasMarker(journal) else { throw Failure.displaced }
                journal.owned = true
            }
            try merge(backup.folders, into: &journal)
            var ids = Set(journal.receipts.map(\.id))
            let now = Date()
            for source in backup.receipts where source.expires > now && ids.insert(source.id).inserted {
                guard source.phase == .saved, !source.path.isEmpty, source.path.first != journal.vault,
                      source.path.last == source.source.name, source.proof.count == 32,
                      source.path == (try Self.path(source.source.url, under: credentials.endpoint)),
                      source.lockedVersion != true || source.versionRule != nil,
                      (source.unlockedAt ?? .distantPast) <= now.addingTimeInterval(120),
                      source.unlockedAt == nil || source.versionRule != nil,
                      source.lockedVersion == true || source.expires <= max(
                        source.deleted.addingTimeInterval(91 * 86400),
                        (source.unlockedAt ?? .distantPast).addingTimeInterval(7 * 86400)),
                      source.deleted <= now.addingTimeInterval(120) else { throw Failure.invalidBackup }
                _ = try url(source.path)
                guard let object = try await DAVFiles.metadata(at: slot(source, in: journal), credentials: credentials) else { continue }
                // Authenticate the actual vault object anew. A stale or tampered package
                // must not enroll an unrelated cloud object for automated expiration.
                guard try await matches(object, source) else { throw Failure.changed }
                var row = source
                // A portable archive is a recovery aid, not a cleanup lease. The exporting
                // machine retains the only clock allowed to purge these specific objects.
                row.managedElsewhere = true
                if row.versionRule != nil { row.versionRule = journal.rules.versionRule(for: row.path)?.id ?? UUID() }
                row.storedTag = DAVContentRequest.strongTag(object.etag)
                row.restoredTo = nil
                journal.receipts.append(row)
            }
            try authorize()
            try save(journal)
        }
    }
}
