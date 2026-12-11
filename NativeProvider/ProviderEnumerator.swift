import FileProvider
import Foundation

final class ProviderEnumerator: NSObject, NSFileProviderEnumerator {
    let provider: NativeProvider
    let container: NSFileProviderItemIdentifier
    private let lock = NSLock()
    private var tasks: [UUID:Task<Void,Never>] = [:]
    private var invalidated = false
    private let opened = ProcessInfo.processInfo.systemUptime
    private static let activeLock = NSLock()
    private static let active = NSHashTable<ProviderEnumerator>.weakObjects()

    init(provider: NativeProvider, container: NSFileProviderItemIdentifier) {
        self.provider = provider
        self.container = container
        super.init()
        if container != .workingSet && container != .rootContainer && container != .trashContainer {
            Self.activeLock.withLock { Self.active.add(self) }
        }
    }
    private func activeFolders() -> [NSFileProviderItemIdentifier] {
        Self.activeLock.withLock {
            Self.active.allObjects.filter { $0.provider.domain.identifier == provider.domain.identifier }
                .sorted { $0.opened > $1.opened }.map(\.container)
        }
    }

    func invalidate() {
        Self.activeLock.withLock { Self.active.remove(self) }
        lock.lock()
        invalidated = true
        let active = tasks.values
        tasks.removeAll()
        lock.unlock()
        active.forEach { $0.cancel() }
    }
    private func run(_ job: @escaping () async -> Void) {
        lock.lock()
        if invalidated {lock.unlock(); Task {await job()}.cancel(); return}
        let key = UUID()
        tasks[key] = Task { [weak self] in await job(); self?.finished(key) }
        lock.unlock()
    }
    private func finished(_ id: UUID) {lock.lock(); tasks.removeValue(forKey:id); lock.unlock()}
    private func fetch(refreshWorkingSet: Bool = false) async throws -> [ProviderItem] {
        try Task.checkCancellation()
        if container == .trashContainer {return []}
        let c = try provider.credentials()
        let readOnly = try provider.isReadOnly()
        let nodes: [(NSFileProviderItemIdentifier,NSFileProviderItemIdentifier,DAVEntry)]
        if container == .workingSet {
            if refreshWorkingSet {
                let due = try provider.index.dueDirectories(endpoint: c.endpoint, preferred: activeFolders())
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for (id, directory) in due {
                        group.addTask { [provider] in
                            do {
                                let entries = try await DAVFiles.list(endpoint: c.endpoint, username: c.username,
                                    password: c.password, directory: directory, timeout: 12)
                                try Task.checkCancellation()
                                let visible = try await ProtectedTrash(c).visible(entries, url: { $0.url })
                                _ = try provider.index.remember(visible, endpoint: c.endpoint, completeDirectory: directory)
                            } catch DAVProbeError.http(let status) where (status == 404 || status == 410) && id != .rootContainer {
                                try provider.index.forget(id)
                            } catch DAVProbeError.http(401) { throw NSFileProviderError(.notAuthenticated) }
                            catch is CancellationError { throw CancellationError() }
                            catch {
                                // Keep the last complete snapshot of an unavailable folder. Other
                                // previously visited folders can continue synchronizing independently.
                            }
                        }
                    }
                    try await group.waitForAll()
                }
            }
            nodes = try await ProtectedTrash(c).visible(provider.index.known(endpoint: c.endpoint), url: { $0.2.url })
        } else {
            let directory = try provider.url(for:container,using:c)
            if try provider.index.isKnownFile(container) {
                guard let e = try await DAVFiles.metadata(at: directory, credentials: c) else { return [] }
                return [try provider.item(e, using: c)]
            }
            let entries = try await DAVFiles.list(endpoint:c.endpoint,username:c.username,password:c.password,directory:directory)
            try Task.checkCancellation()
            let visible = try await ProtectedTrash(c).visible(entries, url: { $0.url })
            nodes = try provider.index.remember(visible,endpoint:c.endpoint,completeDirectory:directory)
        }
        let many = nodes.count > 24
        let files = many ? try ProviderLocalMetadata.storedFiles(in: provider.domain) : []
        let pins = many ? NativeRetentionStore(account: provider.domain.identifier.rawValue).pinnedIdentifiers() : []
        var items = try nodes.map { id, parent, entry in
            try Task.checkCancellation()
            let local = many ? try ProviderLocalMetadata.cached(in: provider.domain, id: id, files: files) : nil
            return try ProviderItem(id: id, parent: parent, entry: entry, domain: provider.domain, readOnly: readOnly,
                                    cachedLocal: local, cachedPinned: many ? pins.contains(id.rawValue) : nil)
        }
        if container == .workingSet { items.append(try provider.root()) }
        return items
    }

    private func versions(_ items:[ProviderItem]) -> [String:String] {
        var result:[String:String] = [:]
        for item in items {
            let v=item.itemVersion
            result[item.itemIdentifier.rawValue]=(v.contentVersion+v.metadataVersion).base64EncodedString()
        }
        return result
    }
    private var pages: ProviderPages { ProviderPages(account: provider.domain.identifier.rawValue, container: container) }

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        run { [self] in
            do {
                try Task.checkCancellation()
                let slice: ProviderPages.Page
                if page.rawValue == NSFileProviderPage.initialPageSortedByName as Data || page.rawValue == NSFileProviderPage.initialPageSortedByDate as Data {
                    let byDate = page.rawValue == NSFileProviderPage.initialPageSortedByDate as Data
                    let items = try await fetch().sorted { left, right in
                        if byDate {
                            let a = left.contentModificationDate ?? .distantPast
                            let b = right.contentModificationDate ?? .distantPast
                            if a != b { return a > b }
                        }
                        let order = left.filename.localizedStandardCompare(right.filename)
                        return order == .orderedSame ? left.itemIdentifier.rawValue < right.itemIdentifier.rawValue : order == .orderedAscending
                    }
                    let anchor = try provider.index.saveSnapshot(versions(items), in: container)
                    slice = try pages.start(rows: items.map(ProviderPages.Row.init), kind: .items,
                                            limit: observer.suggestedPageSize ?? 128, anchor: anchor.rawValue)
                } else {
                    slice = try pages.resume(page.rawValue, kind: .items)
                }
                let result = try slice.rows.compactMap { try $0.item(in: provider.domain) }
                try Task.checkCancellation()
                if !result.isEmpty { observer.didEnumerate(result) }
                observer.finishEnumerating(upTo: slice.next.map(NSFileProviderPage.init(rawValue:)))
            } catch { observer.finishEnumeratingWithError(providerError(error)) }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler(provider.index.latest(container))
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        run { [self] in
            do {
                try Task.checkCancellation()
                let slice: ProviderPages.Page
                if ProviderPages.isContinuation(anchor.rawValue) {
                    slice = try pages.resume(anchor.rawValue, kind: .changes)
                } else {
                    let before = try provider.index.snapshot(anchor, in: container)
                    let items = try await fetch(refreshWorkingSet: true)
                    let after = versions(items)
                    let removed = before.keys.filter { after[$0] == nil }.sorted().map(ProviderPages.Row.init(deleted:))
                    let changed = items.filter { before[$0.itemIdentifier.rawValue] != after[$0.itemIdentifier.rawValue] }
                    let final = try provider.index.saveSnapshot(after, in: container)
                    slice = try pages.start(rows: removed + changed.map(ProviderPages.Row.init), kind: .changes,
                                            limit: observer.suggestedBatchSize ?? 128, anchor: final.rawValue)
                }
                let removed = slice.rows.filter { $0.entry == nil }.map { NSFileProviderItemIdentifier($0.id) }
                let updated = try slice.rows.compactMap { try $0.item(in: provider.domain) }
                try Task.checkCancellation()
                if !removed.isEmpty { observer.didDeleteItems(withIdentifiers: removed) }
                if !updated.isEmpty { observer.didUpdate(updated) }
                provider.index.protect(NSFileProviderSyncAnchor(slice.anchor), in: container)
                observer.finishEnumeratingChanges(upTo: NSFileProviderSyncAnchor(slice.next ?? slice.anchor), moreComing: slice.next != nil)
            } catch { observer.finishEnumeratingWithError(providerError(error)) }
        }
    }
}
