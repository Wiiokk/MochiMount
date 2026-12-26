import FileProvider
import Foundation
import OSLog
import UniformTypeIdentifiers

/// A provider instance owns one domain. Repair only its local directory links,
/// and only after two complete pending snapshots agree with a fresh DAV listing.
final class DirectoryReconciliation: @unchecked Sendable {
    typealias Folder = NativeProviderIndex.PendingFolder
    typealias Result = DirectoryRepairStatus
    typealias Check = @Sendable ([Folder]) async throws -> Result

    private let lock = NSLock()
    private let domain: NSFileProviderDomain
    private let check: Check
    private var stopped = false
    private var sequence: UInt64 = 0
    private var job: Task<Void, Never>?
    private var batch: Set<Folder> = []
    private var last: Result?
    private var nextCheck: TimeInterval = 0
    private static let log = Logger(subsystem: "app.kcloudplus.desktop", category: "DirectoryReconciliation")

    init(_ domain: NSFileProviderDomain, check: Check? = nil) {
        self.domain = domain
        self.check = check ?? { try await Self.reconcile(domain, pending: $0) }
    }

    private func clearLocked() {
        sequence &+= 1
        job?.cancel()
        job = nil
        batch = []
        last = nil
        nextCheck = 0
    }

    func reset() { lock.withLock { clearLocked() } }

    func invalidate() {
        lock.withLock {
            stopped = true
            clearLocked()
        }
    }

    /// A startup check also works when the host has no history to review.
    /// A newer full review supersedes this delayed probe. An empty startup
    /// snapshot never throttles a later, nonempty batch.
    func schedule() {
        lock.withLock {
            guard !stopped, job == nil, ProcessInfo.processInfo.systemUptime >= nextCheck else { return }
            let token = sequence
            let probe = Task.detached(priority: .utility) { [weak self, domain] in
                do {
                    try await Task.sleep(for: .seconds(4))
                    guard let manager = NSFileProviderManager(for: domain) else {
                        throw NSFileProviderError(.providerNotFound)
                    }
                    let rows = try await SystemSetPage.completePendingItems(manager.enumeratorForPendingItems())
                    try Task.checkCancellation()
                    _ = self?.review(rows, startup: token)
                } catch {
                    self?.lock.withLock {
                        guard let self, self.sequence == token else { return }
                        self.job = nil
                        self.nextCheck = ProcessInfo.processInfo.systemUptime + 60
                    }
                }
            }
            job = probe
            DispatchQueue.global().asyncAfter(deadline: .now() + 20) { probe.cancel() }
        }
    }

    private static func status(_ kind: Result.Kind, _ count: Int) -> Result {
        Result(kind: kind, count: count, checkedAt: Date())
    }

    /// nil means a mixed or busy snapshot. Do not infer a pending operation's
    /// direction from isUploaded: downstream delete-if-empty also reports false.
    private static func folders(_ rows: [NSFileProviderItem]) -> [Folder]? {
        var result = [Folder]()
        var identifiers = Set<String>()
        for row in rows {
            guard row.isUploading != true, row.isDownloading != true,
                  (row.uploadingError ?? nil) == nil, (row.downloadingError ?? nil) == nil,
                  row.parentItemIdentifier != .trashContainer,
                  row.contentType?.conforms(to: .directory) == true,
                  identifiers.insert(row.itemIdentifier.rawValue).inserted else { return nil }
            // A missing date requires an independent historical proof in the
            // local index. Never substitute the current remote creation date.
            result.append(.init(id: row.itemIdentifier.rawValue, parent: row.parentItemIdentifier.rawValue,
                                name: row.filename, created: row.creationDate ?? nil))
        }
        return result
    }

    /// Called only with a complete pending set. Never hold this lock over I/O.
    /// A different set, even if the count is unchanged, cannot inherit a result.
    func review(_ rows: [NSFileProviderItem], startup: UInt64? = nil) -> Result? {
        let items = rows.count <= 4096 ? Self.folders(rows) : nil
        let key = Set(items ?? [])
        return lock.withLock {
            guard !stopped else { return nil }
            if let startup {
                guard startup == sequence else { return nil }
                job = nil
            }
            let now = ProcessInfo.processInfo.systemUptime
            if rows.isEmpty {
                let completed = last?.kind == .restored && now <= nextCheck ? last : nil
                clearLocked()
                nextCheck = now + 60
                return completed
            }
            guard let items else {
                clearLocked()
                nextCheck = now + 60
                if rows.count > 4096 { return Self.status(.oversized, rows.count) }
                return Self.status(.busy, rows.count)
            }
            if key != batch { clearLocked() }
            guard job == nil, now >= nextCheck else { return last }
            sequence &+= 1
            let token = sequence
            batch = key
            last = Self.status(.checking, items.count)
            let run = Task.detached(priority: .utility) { [weak self, check] in
                let result: Result
                do {
                    try Task.checkCancellation()
                    result = try await check(items)
                } catch DAVFileError.stale {
                    result = Self.status(.changed, items.count)
                } catch DAVFileError.oversized {
                    result = Self.status(.oversized, items.count)
                } catch {
                    result = Self.status(.unavailable, items.count)
                    if !Task.isCancelled {
                        Self.log.notice("Directory review deferred, code \((error as NSError).code, privacy: .public)")
                    }
                }
                self?.finish(result, token: token)
            }
            job = run
            DispatchQueue.global().asyncAfter(deadline: .now() + 45) { run.cancel() }
            return last
        }
    }

    private func finish(_ result: Result, token: UInt64) {
        lock.withLock {
            guard token == sequence else { return }
            job = nil
            last = result
            let delay: TimeInterval
            switch result.kind {
            case .busy, .changed: delay = 30
            case .unavailable, .checking: delay = 90
            case .restored: delay = 180
            case .insufficientEvidence, .oversized, .noMatch: delay = 600
            }
            nextCheck = ProcessInfo.processInfo.systemUptime + delay
        }
    }

    private static func reconcile(_ domain: NSFileProviderDomain, pending: [Folder]) async throws -> Result {
        let account = domain.identifier.rawValue
        guard !ProviderActivity.shared.hasRunningWork(domain) else { return status(.busy, pending.count) }
        guard let manager = NSFileProviderManager(for: domain) else { return status(.unavailable, pending.count) }
        let login = try NativeProviderVault.read(domain: account)
        let index = NativeProviderIndex(account: account)
        guard let plan = try index.folderRepair(pending, endpoint: login.endpoint) else {
            return status(.noMatch, pending.count)
        }
        let missing = plan.missingCreationEvidenceCount
        guard missing == 0 else { return status(.insufficientEvidence, missing) }
        let access = DAVAccessCredentials(endpoint: login.endpoint, username: login.username,
                                           password: login.password, connectionID: account)
        if let vault = try ProtectedTrash(access).ownedVaultName(),
           try ProtectedTrash.path(plan.url, under: login.endpoint).first == vault {
            return status(.noMatch, pending.count)
        }
        try Task.checkCancellation()
        let items = try await DAVFiles.list(endpoint: login.endpoint, username: login.username,
                                             password: login.password, directory: plan.url,
                                             timeout: 14, requireComplete: true)
        let rows = try await SystemSetPage.completePendingItems(manager.enumeratorForPendingItems())
        guard rows.count == pending.count, let fresh = folders(rows), Set(fresh) == Set(pending) else {
            return status(.changed, pending.count)
        }
        try Task.checkCancellation()
        // This gate only excludes concurrent writes during the local commit.
        // No revoke, credential change, unmount or remote write is performed.
        let count: Int
        do {
            let writes = ProviderPendingWrites.shared
            guard writes.beginRevoke(account) else { return status(.busy, pending.count) }
            defer { writes.endRevoke(account) }
            guard try NativeProviderVault.read(domain: account) == login,
                  !ProviderActivity.shared.hasRunningWork(domain) else { return status(.changed, pending.count) }
            count = try index.restoreFolders(plan, listed: items, endpoint: login.endpoint)
        }
        guard count > 0 else { return status(.noMatch, pending.count) }
        log.notice("Restored \(count, privacy: .public) directory identities, signaling working set")
        try await manager.signalEnumerator(for: .workingSet)
        return status(.restored, count)
    }
}
