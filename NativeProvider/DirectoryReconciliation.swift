import FileProvider
import Foundation
import OSLog
import UniformTypeIdentifiers

/// Some old working sets omitted a directory but kept its children. The
/// system waits for the non-empty directory to disappear. Re-publish positive
/// directory metadata under the original ID, without touching file contents.
final class DirectoryReconciliation: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var nextCheck: TimeInterval = 0
    private var job: Task<Void, Never>?
    private static let log = Logger(subsystem: "app.kcloudplus.desktop", category: "DirectoryReconciliation")

    func invalidate() {
        lock.withLock {
            stopped = true
            job?.cancel()
            job = nil
        }
    }

    func schedule(for domain: NSFileProviderDomain) {
        lock.withLock {
            let now = ProcessInfo.processInfo.systemUptime
            guard !stopped, job == nil, now >= nextCheck else { return }
            nextCheck = now + 900
            let run = Task.detached(priority: .utility) { [weak self] in
                defer { self?.finished() }
                do {
                    // Let a login / reconfiguration finish publishing its first
                    // working set before reading the system's pending snapshot.
                    try await Task.sleep(for: .seconds(4))
                    try await Self.reconcile(domain)
                } catch is CancellationError {
                    return
                } catch {
                    Self.log.notice("Directory reconciliation deferred, code \((error as NSError).code, privacy: .public)")
                }
            }
            job = run
            DispatchQueue.global().asyncAfter(deadline: .now() + 45) { run.cancel() }
        }
    }

    private func finished() { lock.withLock { job = nil } }

    private static func folders(_ manager: NSFileProviderManager) async throws -> [NativeProviderIndex.PendingFolder] {
        let enumerator = manager.enumeratorForPendingItems()
        defer { enumerator.invalidate() }
        let rows = try await SystemSetPage.all(from: enumerator)
        try Task.checkCancellation()
        guard !enumerator.isMaximumSizeReached, rows.count <= 4096 else {
            log.notice("Skipped incomplete or oversized pending snapshot")
            return []
        }
        var result = [NativeProviderIndex.PendingFolder]()
        for row in rows {
            guard row.isUploading != true, row.isDownloading != true,
                  (row.uploadingError ?? nil) == nil, (row.downloadingError ?? nil) == nil else {
                log.notice("Skipped pending snapshot with active or failed transfers")
                return []
            }
            guard row.parentItemIdentifier != .trashContainer,
                  row.contentType?.conforms(to: .directory) == true else {
                log.notice("Skipped pending snapshot with other operations")
                return []
            }
            // macOS also marks a downstream delete-if-empty directory as
            // !isUploaded, even when its previous FP snapshot says uploaded.
            // A pending bit cannot tell us which direction it is going.
            // Require the original creation date, verified again against DAV.
            guard let created = row.creationDate ?? nil else {
                log.notice("Skipped directory snapshot without a creation date")
                return []
            }
            result.append(.init(id: row.itemIdentifier.rawValue, parent: row.parentItemIdentifier.rawValue,
                                name: row.filename, created: created))
        }
        return result
    }

    private static func reconcile(_ domain: NSFileProviderDomain) async throws {
        let account = domain.identifier.rawValue
        guard !ProviderActivity.shared.hasRunningWork(domain),
              let manager = NSFileProviderManager(for: domain) else {
            log.notice("Deferred directory check during an active transfer or domain change")
            return
        }
        let pending = try await folders(manager)
        guard !pending.isEmpty else { return }
        let login = try NativeProviderVault.read(domain: account)
        let index = NativeProviderIndex(account: account)
        guard let plan = try index.folderRepair(pending, endpoint: login.endpoint) else {
            log.notice("No matching disconnected directories in \(pending.count, privacy: .public) pending items")
            return
        }
        let access = DAVAccessCredentials(endpoint: login.endpoint, username: login.username,
                                           password: login.password, connectionID: account)
        if let vault = try ProtectedTrash(access).ownedVaultName(),
           try ProtectedTrash.path(plan.url, under: login.endpoint).first == vault { return }
        let items = try await DAVFiles.list(endpoint: login.endpoint, username: login.username,
                                             password: login.password, directory: plan.url,
                                             timeout: 14, requireComplete: true)
        let fresh = try await folders(manager)
        guard fresh.count == pending.count, Set(fresh) == Set(pending) else {
            log.notice("Deferred directory check after pending snapshot changed")
            return
        }
        try Task.checkCancellation()
        // Exclude concurrent writes only during the short local commit.
        // This gate never changes credentials, unmounts the domain or sends a DAV request.
        let count: Int
        do {
            let writes = ProviderPendingWrites.shared
            guard writes.beginRevoke(account) else {
                log.notice("Deferred directory repair during provider operation")
                return
            }
            defer { writes.endRevoke(account) }
            guard try NativeProviderVault.read(domain: account) == login,
                  !ProviderActivity.shared.hasRunningWork(domain) else { return }
            count = try index.restoreFolders(plan, listed: items, endpoint: login.endpoint)
        }
        guard count > 0 else { return }
        log.notice("Restored \(count, privacy: .public) directory identities, signaling working set")
        try await manager.signalEnumerator(for: .workingSet)
    }
}
