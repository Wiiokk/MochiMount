import FileProvider
import Foundation
import CryptoKit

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
    private func refreshWorkingSet(_ c: DAVAccessCredentials) async throws {
        let due = try provider.index.dueDirectories(endpoint: c.endpoint, preferred: activeFolders())
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (id, directory) in due {
                group.addTask { [provider] in
                    do {
                        let ticket = try provider.index.beginListing(id, at: directory, endpoint: c.endpoint)
                        let entries: [DAVEntry]
                        do {
                            entries = try await DAVFiles.list(endpoint: c.endpoint, username: c.username,
                                password: c.password, directory: directory, timeout: 12, requireComplete: true)
                        } catch DAVProbeError.http(let status) where (status == 404 || status == 410) && id != .rootContainer {
                            // Never purge a stale path that was moved or written during the request.
                            try Task.checkCancellation()
                            try provider.index.confirmMissingFolder(ticket)
                            return
                        }
                        try Task.checkCancellation()
                        let absent = try await self.verifyOmissions(ticket, directory: directory, returned: entries, using: c)
                        let visible = try await ProtectedTrash(c).visible(entries, url: { $0.url })
                        _ = try self.commit(visible, from: entries, ticket: ticket, directory: directory,
                                            endpoint: c.endpoint, absent: absent)
                    } catch DAVProbeError.http(401) { throw NSFileProviderError(.notAuthenticated) }
                    catch is CancellationError { throw CancellationError() }
                    catch {
                        // Keep the last complete listing for an unavailable or changing folder.
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    private func verifyOmissions(_ ticket: NativeProviderIndex.DirectoryRead, directory: URL,
                                 returned: [DAVEntry], using c: DAVAccessCredentials) async throws -> [URL] {
        let missing = try provider.index.omittedPopulatedFolders(ticket, returned: returned, endpoint: c.endpoint)
        guard !missing.isEmpty else { return [] }
        // One incomplete HTTP 207 must not prune whole folders. For large
        // changes check the complete listing again instead of issuing an
        // unbounded number of depth-zero requests in a File Provider callback.
        if missing.count > 3 {
            let next = try await DAVFiles.list(endpoint: c.endpoint, username: c.username,
                                              password: c.password, directory: directory,
                                              timeout: 12, requireComplete: true)
            guard Set(returned.map { Data($0.name.utf8) }) == Set(next.map { Data($0.name.utf8) })
            else { throw DAVFileError.stale }
        }
        // A repeated, identically truncated 207 is still not proof. Commit only
        // individually confirmed paths. The next visit checks the next batch.
        let probes = Array(missing.prefix(3))
        for target in probes {
            try Task.checkCancellation()
            guard try await DAVFiles.metadata(at: target, credentials: c, timeout: 8) == nil else {
                throw DAVFileError.stale
            }
        }
        return probes
    }

    private func fetch() async throws -> [ProviderItem] {
        try Task.checkCancellation()
        if container == .trashContainer {return []}
        let c = try provider.credentials()
        let readOnly = try provider.isReadOnly()
        let nodes: [(NSFileProviderItemIdentifier,NSFileProviderItemIdentifier,DAVEntry)]
        if container == .workingSet {
            nodes = try await ProtectedTrash(c).visible(provider.index.known(endpoint: c.endpoint), url: { $0.2.url })
        } else {
            let directory = try provider.url(for:container,using:c)
            if try provider.index.isKnownFile(container) {
                guard let e = try await DAVFiles.metadata(at: directory, credentials: c) else { return [] }
                return [try provider.item(e, using: c)]
            }
            do {
                nodes = try await list(directory, using: c)
            } catch DAVFileError.stale {
                // A Finder upload or rename won the race. Resolve by identifier
                // and retry once. A second race is a temporary failure.
                try Task.checkCancellation()
                let current = try provider.url(for: container, using: c)
                do { nodes = try await list(current, using: c) }
                catch DAVFileError.stale { throw NSFileProviderError(.serverUnreachable) }
            }
        }
        return try materialize(nodes, readOnly: readOnly, includeRoot: container == .workingSet)
    }

    private func list(_ directory: URL, using c: DAVAccessCredentials) async throws -> [NativeProviderIndex.Node] {
        let ticket = try provider.index.beginListing(container, at: directory, endpoint: c.endpoint)
        let entries = try await DAVFiles.list(endpoint: c.endpoint, username: c.username, password: c.password,
                                              directory: directory, requireComplete: true)
        try Task.checkCancellation()
        let absent = try await verifyOmissions(ticket, directory: directory, returned: entries, using: c)
        let visible = try await ProtectedTrash(c).visible(entries, url: { $0.url })
        return try commit(visible, from: entries, ticket: ticket, directory: directory,
                          endpoint: c.endpoint, absent: absent)
    }

    private func commit(_ visible: [DAVEntry], from entries: [DAVEntry], ticket: NativeProviderIndex.DirectoryRead,
                        directory: URL, endpoint: URL, absent: [URL]) throws -> [NativeProviderIndex.Node] {
        // An explicitly verified private trash vault must stay out of Finder even
        // if it used to be cached before its ownership marker was recovered.
        var excluded = absent
        if visible.count != entries.count {
            let included = Set(visible.map(\.url))
            excluded += entries.lazy.map(\.url).filter { !included.contains($0) }
        }
        return try provider.index.remember(visible, endpoint: endpoint, completeDirectory: directory,
                                           expecting: ticket, confirmedRemovals: excluded)
    }

    private func materialize(_ nodes: [NativeProviderIndex.Node], readOnly: Bool, includeRoot: Bool) throws -> [ProviderItem] {
        let many = nodes.count > 24
        let files = many ? try ProviderLocalMetadata.storedFiles(in: provider.domain) : []
        let pins = many ? NativeRetentionStore(account: provider.domain.identifier.rawValue).pinnedIdentifiers() : []
        var items = try nodes.map { id, parent, entry in
            try Task.checkCancellation()
            let local = many ? try ProviderLocalMetadata.cached(in: provider.domain, id: id, files: files) : nil
            return try ProviderItem(id: id, parent: parent, entry: entry, domain: provider.domain, readOnly: readOnly,
                                    cachedLocal: local, cachedPinned: many ? pins.contains(id.rawValue) : nil)
        }
        if includeRoot { items.append(try provider.root()) }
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

    // These inputs are kept outside SQLite. Check them before reusing any
    // baseline, including after a restart or a timed pin expiring in sleep.
    private func workingContext(_ login: DAVAccessCredentials, readOnly: Bool, vault: String?) throws -> String {
        let account = provider.domain.identifier.rawValue
        let pins = try NativeRetentionStore(account: account).readinessPins(includeFiles: true)
        let folder = try ProviderStorage.directory(provider.domain)
        var digest = SHA256()
        func add(_ value: String) { digest.update(data: Data(value.utf8)); digest.update(data: Data([0])) }
        add("working-set/1")
        add(login.endpoint.absoluteString)
        add(account)
        add(String(readOnly))
        add(vault ?? "")
        for pin in pins.sorted(by: { $0.identifier < $1.identifier }) {
            add(pin.identifier)
            add(String(pin.pinned))
            add(pin.keepUntil.map { String($0.timeIntervalSince1970) } ?? "")
        }
        for name in try ProviderLocalMetadata.storedFiles(in: provider.domain).sorted() {
            try Task.checkCancellation()
            add(name)
            let data = try Data(contentsOf: folder.appendingPathComponent(name))
            digest.update(data: Data(SHA256.hash(data: data)))
        }
        return Data(digest.finalize()).base64EncodedString()
    }

    private func changes(from anchor: NSFileProviderSyncAnchor, limit: Int) async throws -> ProviderPages.Page {
        let index = provider.index
        var tracking: NativeProviderIndex.WorkingRead?
        var credentials: DAVAccessCredentials?
        var context = ""
        var readOnly = true
        if container == .workingSet {
            let login = try provider.credentials()
            credentials = login
            // A local fast path must not skip the remote rotation.
            try await refreshWorkingSet(login)
            try Task.checkCancellation()
            readOnly = try provider.isReadOnly()
            let vault = try ProtectedTrash(login).ownedVaultName()
            // Ancillary metadata may change while listed. Fall back to the
            // regular comparison instead of blocking the entire working set.
            context = (try? workingContext(login, readOnly: readOnly, vault: vault)) ?? ""
            try Task.checkCancellation()
            let current = try index.beginWorkingRead(from: anchor, context: context, vault: vault)
            if current.changed?.isEmpty == true {
                return ProviderPages.Page(rows: [], next: nil, anchor: anchor.rawValue)
            }
            tracking = current
        }
        let before = try index.snapshot(anchor, in: container)
        let items: [ProviderItem]
        var after: [String:String]
        if let tracking, let login = credentials, let changed = tracking.changed,
           let nodes = try index.changedNodes(tracking, endpoint: login.endpoint, previous: before) {
            items = try materialize(nodes, readOnly: readOnly, includeRoot: false)
            after = before
            for id in changed { after.removeValue(forKey: id) }
            after.merge(versions(items)) { _, current in current }
        } else {
            items = try await fetch()
            after = versions(items)
        }
        try Task.checkCancellation()
        let removed = before.keys.filter { after[$0] == nil }.sorted().map(ProviderPages.Row.init(deleted:))
        let changed = items.filter { before[$0.itemIdentifier.rawValue] != after[$0.itemIdentifier.rawValue] }
        let final: NSFileProviderSyncAnchor
        if !anchor.rawValue.isEmpty && removed.isEmpty && changed.isEmpty && index.latest(container) == anchor {
            final = anchor
        } else {
            final = try index.saveSnapshot(after, in: container)
        }
        let page = try pages.start(rows: removed + changed.map(ProviderPages.Row.init), kind: .changes,
                                   limit: limit, anchor: final.rawValue)
        if let tracking, let login = credentials {
            let vault = try ProtectedTrash(login).ownedVaultName()
            try Task.checkCancellation()
            if !context.isEmpty, (try? workingContext(login, readOnly: provider.isReadOnly(), vault: vault)) == context {
                try index.finishWorkingRead(tracking, anchor: final)
            }
        }
        return page
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        run { [self] in
            do {
                try Task.checkCancellation()
                let slice: ProviderPages.Page
                if ProviderPages.isContinuation(anchor.rawValue) {
                    slice = try pages.resume(anchor.rawValue, kind: .changes)
                } else {
                    slice = try await changes(from: anchor, limit: observer.suggestedBatchSize ?? 128)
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
