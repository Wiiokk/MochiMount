import Darwin
import FileProvider
import Foundation

/// Enumerate the system's materialized or pending set. An empty page is the required starting cookie.
final class SystemSetPage: NSObject, NSFileProviderEnumerationObserver, @unchecked Sendable {
    typealias Page = ([NSFileProviderItem], NSFileProviderPage?)
    private let lock = NSLock()
    private var items: [NSFileProviderItem] = []
    private var continuation: CheckedContinuation<Page, Error>?
    private var ended = false

    func didEnumerate(_ updatedItems: [NSFileProviderItem]) {
        lock.withLock { if !ended { items.append(contentsOf: updatedItems) } }
    }
    func finishEnumerating(upTo nextPage: NSFileProviderPage?) {
        finish { .success(($0, nextPage)) }
    }
    func finishEnumeratingWithError(_ error: Error) { finish { _ in .failure(error) } }

    private func finish(_ result: ([NSFileProviderItem]) -> Result<Page, Error>) {
        lock.lock()
        guard !ended else { lock.unlock(); return }
        ended = true
        let waiter = continuation
        continuation = nil
        let response = result(items)
        items.removeAll()
        lock.unlock()
        waiter?.resume(with: response)
    }

    private func read(_ enumerator: NSFileProviderEnumerator, cookie: NSFileProviderPage) async throws -> Page {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter in
                lock.lock()
                guard !ended else { lock.unlock(); waiter.resume(throwing: CancellationError()); return }
                continuation = waiter
                lock.unlock()
                enumerator.enumerateItems(for: self, startingAt: cookie)
            }
        } onCancel: { self.finishEnumeratingWithError(CancellationError()) }
    }

    static func all(from enumerator: NSFileProviderEnumerator) async throws -> [NSFileProviderItem] {
        var page: NSFileProviderPage? = NSFileProviderPage(Data())
        var rows: [NSFileProviderItem] = []
        var visited = Set<Data>()
        while let cookie = page {
            try Task.checkCancellation()
            guard visited.insert(cookie.rawValue).inserted else { throw NSFileProviderError(.pageExpired) }
            let result = try await SystemSetPage().read(enumerator, cookie: cookie)
            rows += result.0
            page = result.1
        }
        return rows
    }
}

enum ProviderCacheDisk {
    static func scan(domain: NSFileProviderDomain, reserveGiB: Int = 0, maintain: Bool = false,
                     busy: ([String]) -> Bool = { _ in false }) async throws -> CacheDiskUsage {
        guard let manager = NSFileProviderManager(for: domain) else { throw NSFileProviderError(.providerNotFound) }
        let root = try await manager.getUserVisibleURL(for: .rootContainer)
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        let threshold = CacheDiskPressure.bytes(reserveGiB)
        let diskFree = CacheDiskPressure.available(at: root)
        let pressure = threshold > 0 && (diskFree ?? .max) < threshold
        let materialized = manager.enumeratorForMaterializedItems()
        defer { materialized.invalidate() }
        let localItems = try await SystemSetPage.all(from: materialized)
        let pending = manager.enumeratorForPendingItems()
        defer { pending.invalidate() }
        let pendingRows = try? await SystemSetPage.all(from: pending)
        let pendingIDs = Set((pendingRows ?? []).map(\.itemIdentifier))
        let blocked = try? CacheUploadGuard.protectedIDs(ProviderActivity.shared.snapshot(domain))
        let incompletePending = pendingRows == nil || pending.isMaximumSizeReached || blocked == nil
        let store = NativeRetentionStore(account: domain.identifier.rawValue)
        let index = NativeProviderIndex(account: domain.identifier.rawValue)
        let policy = try store.storagePolicy()
        var pins = Set(try store.readinessPins(includeFiles: true).map(\.identifier))
        let base = root.standardizedFileURL.pathComponents
        var catalog: [CacheResident] = []
        var catalogued = Set<String>()
        var allocations = [NSFileProviderItemIdentifier: Int64]()
        var parents: [NSFileProviderItemIdentifier: NSFileProviderItemIdentifier] = [:]
        for item in localItems {
            parents[item.itemIdentifier] = item.parentItemIdentifier
            if item.contentPolicy == .downloadEagerlyAndKeepDownloaded { pins.insert(item.itemIdentifier.rawValue) }
        }
        func ancestry(_ id: NSFileProviderItemIdentifier) throws -> [NSFileProviderItemIdentifier] {
            var result = [id]
            var seen: Set<NSFileProviderItemIdentifier> = [id]
            var next = id
            while next != .rootContainer {
                guard let parent = parents[next], seen.insert(parent).inserted else { return try index.ancestors(of: id) }
                result.append(parent)
                next = parent
            }
            return result
        }
        var allocation = CacheAllocation()
        allocation.partial = incompletePending
        var candidates: [NativeRetentionStore.PressureFile] = []
        for item in localItems {
            try Task.checkCancellation()
            guard item.itemIdentifier != .rootContainer, item.contentType?.conforms(to: .directory) != true else { continue }
            do {
                let url = try await manager.getUserVisibleURL(for: item.itemIdentifier)
                let granted = url.startAccessingSecurityScopedResource()
                defer { if granted { url.stopAccessingSecurityScopedResource() } }
                var info = stat()
                guard lstat(url.path, &info) == 0 else {
                    if errno != ENOENT { allocation.partial = true }
                    continue
                }
                guard (info.st_mode & S_IFMT) == S_IFREG, (info.st_flags & UInt32(SF_DATALESS)) == 0 else { continue }
                let chain = try? ancestry(item.itemIdentifier)
                let path = url.standardizedFileURL.pathComponents
                let relative = Array(path.dropFirst(base.count))
                let expected = chain?.last == .rootContainer && path.starts(with: base) && !relative.isEmpty && chain?.count == relative.count + 1
                let lineage = chain?.map(\.rawValue) ?? []
                if !expected { allocation.partial = true }
                let unresolved = blocked?.isDisjoint(with: lineage) == false
                let excluded = policy.excludes(lineage)
                let hardLink = info.st_nlink != 1
                let group: CacheAllocation.Kind
                if pins.contains(item.itemIdentifier.rawValue) || chain?.contains(where: { pins.contains($0.rawValue) }) == true {
                    group = .held
                } else if !expected || hardLink || excluded || unresolved || busy(lineage) || incompletePending || chain?.contains(where: pendingIDs.contains) == true
                            || item.isUploading == true || item.isUploaded == false || (item.uploadingError ?? nil) != nil {
                    group = .protected
                } else { group = .reclaimable }
                let reason: String
                if excluded { reason = "已排除自动清理" }
                else if hardLink { reason = "文件有多个硬链接" }
                else if incompletePending || !expected { reason = "访达尚未确认同步状态" }
                else if unresolved || (item.uploadingError ?? nil) != nil { reason = "上传异常，保留本地文件" }
                else { reason = "上传中或有待同步更改" }
                allocation.add(info, as: group, reason: group == .protected ? reason : nil)
                let candidate = store.pressureFile(item.itemIdentifier, info: info)
                let bytes = max(0, Int64(info.st_blocks)) * 512
                if !maintain && expected && catalogued.insert("\(info.st_dev)/\(info.st_ino)").inserted {
                    catalog.append(CacheResident(id: item.itemIdentifier.rawValue, path: relative,
                        parents: Array(lineage.dropFirst().dropLast().reversed()), bytes: bytes,
                        logical: info.st_size, accessed: candidate.accessed,
                        state: group == .reclaimable ? .candidate : (group == .held ? .held : .protected),
                        reason: group == .protected ? reason : nil, token: CacheResident.stamp(info)))
                }
                if maintain, group == .reclaimable, bytes > 0, allocations[item.itemIdentifier] == nil,
                   pressure || candidate.accessed < Date().addingTimeInterval(-3600) {
                    if !pressure, let smart = policy.smart, smart.extendFrequent,
                       try store.recentUsage(item.itemIdentifier).count >= 3 { continue }
                    candidates.append(candidate)
                    allocations[item.itemIdentifier] = bytes
                }
            } catch { allocation.partial = true }
        }
        var result = allocation.usage(available: diskFree)
        result.policy = policy
        if !maintain {
            // Bound the IPC reply independently from the number of files in the drive.
            var remaining = 4_000_000
            var rows: [CacheResident] = []
            let encoder = JSONEncoder()
            for row in CacheResident.ranked(catalog, idleDays: 0) {
                guard rows.count < 10_000, remaining > 0 else { break }
                let cost = try encoder.encode(row).count + 1
                if remaining < cost { break }
                rows.append(row)
                remaining -= cost
            }
            result.catalog = rows
            result.omittedCount = catalog.count - rows.count
        } else if !result.isPartial {
            var over = max(0, result.totalBytes - (policy.budget ?? .max))
            if pressure || over > 0 {
                // Count submitted evictions once. APFS may defer reclaiming physical blocks.
                try await store.relievePressure(candidates, threshold: 1, available: {
                    guard let free = CacheDiskPressure.available(at: root) else { return nil }
                    return over > 0 || free < threshold ? 0 : 1
                }, ancestors: index.ancestors(of:), visibleURL: manager.getUserVisibleURL(for:), evict: { id in
                    let chain = try index.ancestors(of: id)
                    guard !busy(chain.map(\.rawValue)), store.allowsRelease(chain),
                          try store.storagePolicy() == policy else { throw CocoaError(.fileReadNoPermission) }
                    try await manager.evictItem(identifier: id)
                    over = max(0, over - (allocations[id] ?? 0))
                    if !store.allowsRelease(try index.ancestors(of: id)) {
                        try await manager.requestDownloadForItem(withIdentifier: id)
                    }
                })
            }
        }
        return result
    }
}
