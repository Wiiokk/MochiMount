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
    static func scan(domain: NSFileProviderDomain, reserveGiB: Int = 0) async throws -> CacheDiskUsage {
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
        let incompletePending = pendingRows == nil || pending.isMaximumSizeReached
        let store = NativeRetentionStore(account: domain.identifier.rawValue)
        let index = NativeProviderIndex(account: domain.identifier.rawValue)
        var pins = store.pinnedIdentifiers()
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
                let group: CacheAllocation.Kind
                if pins.contains(item.itemIdentifier.rawValue) || chain?.contains(where: { pins.contains($0.rawValue) }) == true {
                    group = .held
                } else if incompletePending || chain == nil || chain?.contains(where: pendingIDs.contains) == true
                            || item.isUploading == true || item.isUploaded == false || (item.uploadingError ?? nil) != nil {
                    group = .protected
                } else { group = .reclaimable }
                let reason: String
                if incompletePending || chain == nil { reason = "访达尚未确认同步状态" }
                else if (item.uploadingError ?? nil) != nil { reason = "上传异常，保留本地文件" }
                else { reason = "上传中或有待同步更改" }
                allocation.add(info, as: group, reason: group == .protected ? reason : nil)
                if pressure, group == .reclaimable, info.st_nlink == 1, info.st_blocks > 0 {
                    candidates.append(store.pressureFile(item.itemIdentifier, info: info))
                }
            } catch { allocation.partial = true }
        }
        if pressure {
            try await store.relievePressure(candidates, threshold: threshold, available: { CacheDiskPressure.available(at: root) },
                                           ancestors: index.ancestors(of:), visibleURL: manager.getUserVisibleURL(for:),
                                           evict: manager.evictItem(identifier:))
        }
        return allocation.usage(available: diskFree)
    }
}
