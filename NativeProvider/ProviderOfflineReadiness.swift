import Darwin
import FileProvider
import Foundation

/// The broker exits after every request. Keep one scan in the extension per domain and
/// return partial results promptly even if a DAV folder takes minutes to enumerate.
actor ProviderOfflineReadiness {
    static let shared = ProviderOfflineReadiness()

    private struct Scan {
        let generation = UUID()
        var snapshot = FinderOfflineSnapshot()
        var task: Task<Void, Never>?
    }
    private var scans: [String: Scan] = [:]

    func invalidate(_ domain: NSFileProviderDomain) {
        for prefix in ["live:", "local:"] {
            scans.removeValue(forKey: prefix + domain.identifier.rawValue)?.task?.cancel()
        }
    }

    func snapshot(_ domain: NSFileProviderDomain, refresh: Bool, localOnly: Bool = false) -> FinderOfflineSnapshot {
        let key = (localOnly ? "local:" : "live:") + domain.identifier.rawValue
        if let current = scans[key] {
            if current.snapshot.scanning { return current.snapshot }
            let interval: TimeInterval = current.snapshot.error == nil && current.snapshot.folders.allSatisfy(\.isReady) ? 300 : (localOnly ? 10 : 60)
            if !refresh, let date = current.snapshot.checkedAt, Date().timeIntervalSince(date) < interval { return current.snapshot }
        }
        var scan = Scan()
        scan.snapshot.localOnly = localOnly
        let generation = scan.generation
        scan.task = Task {
            do {
                try await OfflineTree.scan(domain, localOnly: localOnly) { [weak self] folders in
                    await self?.update(folders, key: key, generation: generation)
                }
                finish(key: key, generation: generation, error: nil)
            } catch {
                finish(key: key, generation: generation, error: error.localizedDescription)
            }
        }
        scans[key] = scan
        return scan.snapshot
    }

    private func update(_ folders: [FinderOfflineFolder], key: String, generation: UUID) {
        guard scans[key]?.generation == generation else { return }
        scans[key]?.snapshot.folders = folders
    }

    private func finish(key: String, generation: UUID, error: String?) {
        guard scans[key]?.generation == generation else { return }
        scans[key]?.snapshot.scanning = false
        scans[key]?.snapshot.checkedAt = Date()
        scans[key]?.snapshot.error = error
        scans[key]?.task = nil
    }
}

enum OfflineTree {
    struct Node {
        let id: NSFileProviderItemIdentifier?
        let nearestID: NSFileProviderItemIdentifier
        let entry: DAVEntry
        let relative: String
    }

    struct Transfer: Decodable {
        let itemID: String?
        let direction: String?
        let state: String
        let message: String
        let resolvedBy: UUID?
    }

    static func scan(_ domain: NSFileProviderDomain, localOnly: Bool = false,
                     publish: ([FinderOfflineFolder]) async -> Void) async throws {
        let account = domain.identifier.rawValue
        let store = NativeRetentionStore(account: account)
        let index = NativeProviderIndex(account: account)
        let inventory = OfflineInventory.Store(account: account)
        let pins = try store.readinessPins(includeFiles: true)
        try? inventory.purgeUnpinned(keeping: Set(pins.map(\.identifier)))
        var folders: [FinderOfflineFolder] = []
        for pin in pins {
            try Task.checkCancellation()
            let known = try index.cachedEntry(for: .init(pin.identifier))
            folders.append(FinderOfflineFolder(id: pin.identifier, name: known?.entry.name ?? pin.name ?? tr("保留项目"),
                keepUntil: pin.pinned ? nil : pin.keepUntil, singleFile: (known?.entry.isDirectory ?? pin.isDirectory) == false,
                localOnly: localOnly))
        }
        folders.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        await publish(folders)
        guard !folders.isEmpty else { return }
        guard let manager = NSFileProviderManager(for: domain) else { throw NSFileProviderError(.providerNotFound) }
        // A local check never reads the keychain and never makes a DAV request.
        let latest = (try? latestDownloads(domain)) ?? [:]
        for offset in folders.indices {
            try Task.checkCancellation()
            let id = NSFileProviderItemIdentifier(folders[offset].id)
            let initial = folders[offset]
            do {
                if localOnly {
                    folders[offset] = try await local(initial, inventory: inventory, index: index, manager: manager, transfers: latest)
                } else {
                    let login = try NativeProviderVault.read(domain: account)
                    let url = try index.url(for: id, endpoint: login.endpoint)
                    let root: DAVEntry
                    if initial.singleFile == true {
                        let credentials = DAVAccessCredentials(endpoint: login.endpoint, username: login.username,
                                                               password: login.password, connectionID: account)
                        guard let file = try await DAVFiles.metadata(at: url, credentials: credentials, timeout: 18),
                              !file.isDirectory else { throw NSFileProviderError(.noSuchItem) }
                        root = file
                    } else {
                        root = DAVEntry(url: url, name: initial.name, isDirectory: true, size: nil, createdAt: nil, modifiedAt: nil, etag: nil)
                    }
                    let start = Node(id: id, nearestID: id, entry: root, relative: "")
                    var items: [OfflineInventory.Entry] = []
                    let scan = try await walk(start, folder: initial, children: { node in
                        let entries = try await DAVFiles.list(endpoint: login.endpoint, username: login.username, password: login.password,
                                                              directory: node.entry.url, timeout: 20, requireComplete: true)
                        let known = try node.id.map { try index.offlineChildIDs(in: node.entry.url, parent: $0, endpoint: login.endpoint) } ?? [:]
                        return entries.map { entry in
                            let child = known[entry.name]
                            return Node(id: child, nearestID: child ?? node.nearestID, entry: entry,
                                        relative: node.relative.isEmpty ? entry.name : node.relative + "/" + entry.name)
                        }
                    }, observation: { node in
                        items.append(.init(id: node.id?.rawValue, relative: node.relative, directory: node.entry.isDirectory, size: node.entry.size))
                        return try await observe(node, manager: manager, latest: latest)
                    }, publish: { partial in
                        folders[offset] = partial
                        await publish(folders)
                    })
                    guard try index.url(for: id, endpoint: login.endpoint) == url, store.isPinned(id) else { throw DAVFileError.stale }
                    folders[offset] = scan
                    if scan.unreadDirectories == 0 {
                        let snapshot = OfflineInventory(root: initial.id, checkedAt: Date(), items: items)
                        do {
                            try Task.checkCancellation()
                            try inventory.save(snapshot)
                            folders[offset].manifestDate = snapshot.checkedAt
                        } catch is CancellationError { throw CancellationError() }
                        catch { folders[offset].inventoryWarning = tr("未保存本次清单，下次离线检查可能使用较早的记录。") }
                    } else if let cached = try? await local(initial, inventory: inventory, index: index, manager: manager, transfers: latest) {
                        folders[offset] = cached
                        folders[offset].inventoryWarning = tr("云端目录读取不完整，已改用上次清单。")
                    }
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                if !localOnly, let cached = try? await local(initial, inventory: inventory, index: index, manager: manager, transfers: latest) {
                    folders[offset] = cached
                    folders[offset].inventoryWarning = tr("无法连接或核对云端，已改用上次清单。")
                } else {
                    folders[offset].unreadDirectories += 1
                    let detail = localOnly ? tr("没有可用的本机清单，联网后请点「联网检查」。") : error.localizedDescription
                    folders[offset].detail(id: id.rawValue, path: initial.name, message: detail, retry: false, problem: true)
                }
            }
            folders[offset].finished = true
            await publish(folders)
        }
    }

    static func latestDownloads(_ domain: NSFileProviderDomain) throws -> [String: Transfer] {
        let data = try ProviderActivity.shared.snapshot(domain)
        let transfers = try JSONDecoder().decode([Transfer].self, from: data)
        var recent: [String: Transfer] = [:]
        for transfer in transfers where transfer.direction == "download" {
            if let id = transfer.itemID, recent[id] == nil { recent[id] = transfer }
        }
        return recent
    }

    static func observe(_ node: Node, manager: NSFileProviderManager, latest: [String: Transfer]) async throws -> Pending? {
        guard let id = node.id else { return (tr("等待访达识别此项目，可在上级文件夹查看。"), false, false) }
        if try await onDisk(node, id: id, visibleURL: manager.getUserVisibleURL(for:)) { return nil }
        if node.entry.isDirectory { return (tr("等待访达保留目录"), true, false) }
        let transfer = latest[id.rawValue]
        let failed = transfer?.state == "failed" && transfer?.resolvedBy == nil
        let message = failed ? (transfer?.message ?? tr("下载失败")) :
            (transfer?.state == "running" ? tr("正在下载") : tr("等待访达下载"))
        return (message, transfer?.state != "running", failed)
    }

    static func local(_ folder: FinderOfflineFolder, inventory: OfflineInventory.Store, index: NativeProviderIndex,
                      manager: NSFileProviderManager, transfers: [String: Transfer]) async throws -> FinderOfflineFolder {
        let rootID = NSFileProviderItemIdentifier(folder.id)
        guard let root = try index.cachedEntry(for: rootID)?.entry else { throw NSFileProviderError(.noSuchItem) }
        let snapshot: OfflineInventory
        if let saved = try? inventory.load(folder.id) { snapshot = saved }
        else if !root.isDirectory {
            // A single pin does not need a folder manifest. It may predate the first online scan.
            snapshot = .init(root: folder.id, checkedAt: .distantPast,
                             items: [.init(id: folder.id, relative: "", directory: false, size: root.size)])
        } else { throw NSFileProviderError(.noSuchItem) }
        var result = folder
        result.localOnly = true
        result.manifestDate = snapshot.checkedAt == .distantPast ? nil : snapshot.checkedAt
        guard snapshot.items.first?.directory == root.isDirectory else { throw DAVFileError.stale }
        let base = try await manager.getUserVisibleURL(for: rootID).standardizedFileURL
        let late = try index.offlineIDs(root: rootID, relative: snapshot.items.filter { $0.id == nil }.map(\.relative))
        for item in snapshot.items {
            try Task.checkCancellation()
            let child = item.id.map { NSFileProviderItemIdentifier($0) } ?? late[item.relative]
            let path = item.relative.isEmpty ? folder.name : item.relative
            let entry = DAVEntry(url: root.url, name: path, isDirectory: item.directory,
                                 size: item.size, createdAt: nil, modifiedAt: nil, etag: nil)
            let node = Node(id: child, nearestID: child ?? rootID, entry: entry, relative: item.relative)
            let pending: Pending?
            do {
                guard let child else { throw DAVFileError.stale }
                let visible = try await manager.getUserVisibleURL(for: child)
                guard visible.standardizedFileURL.pathComponents == base.pathComponents + item.relative.split(separator: "/").map(String.init)
                else { throw DAVFileError.stale }
                if try await onDisk(node, id: child, visibleURL: { _ in visible }) { pending = nil }
                else if transfers[child.rawValue]?.state == "running" { pending = (tr("正在下载"), false, false) }
                else { pending = (tr("本机缺少副本或大小与清单不一致"), true, false) }
            } catch is CancellationError { throw CancellationError() }
            catch { pending = child == nil ? (tr("等待访达识别，打开父目录后再检查。"), false, false) : (tr("项目位置有变化，请联网重新检查。"), false, true) }
            if item.directory { if pending != nil { result.waitingDirectories += 1 } }
            else { result.file(bytes: item.size, available: pending == nil) }
            if let pending {
                result.detail(id: node.nearestID.rawValue, targetsParent: child == nil, path: path,
                              message: pending.message, retry: pending.retry, problem: pending.problem)
            }
        }
        return result
    }

    static func requestDownloads(_ input: CacheToolRequest, domain: NSFileProviderDomain,
                                 manager: NSFileProviderManager) async throws -> CacheToolResult {
        guard let folder = input.folder, UUID(uuidString: folder) != nil, let targets = input.targets, targets.count <= 32
        else { throw NSFileProviderError(.noSuchItem) }
        let parent = NSFileProviderItemIdentifier(folder)
        let account = domain.identifier.rawValue
        let store = NativeRetentionStore(account: account)
        let index = NativeProviderIndex(account: account)
        let latest = try latestDownloads(domain)
        guard store.isPinned(parent), let root = try index.cachedEntry(for: parent)?.entry else { throw NSFileProviderError(.noSuchItem) }
        var requested = 0
        for id in Set(targets) {
            try Task.checkCancellation()
            let item = NSFileProviderItemIdentifier(id)
            do {
                guard UUID(uuidString: id) != nil, (root.isDirectory || item == parent),
                      store.isPinned(parent), latest[id]?.state != "running",
                      let entry = try index.cachedEntry(for: item)?.entry else { continue }
                let chain = try index.ancestors(of: item)
                let node = Node(id: item, nearestID: item, entry: entry, relative: entry.name)
                guard chain.contains(parent), !ProviderPendingWrites.shared.isBusy(domain: account, items: chain.map(\.rawValue)),
                      try await !onDisk(node, id: item, visibleURL: manager.getUserVisibleURL(for:)),
                      store.isPinned(parent), try index.ancestors(of: item) == chain else { continue }
                try Task.checkCancellation()
                try await manager.requestDownloadForItem(withIdentifier: item)
                requested += 1
            } catch is CancellationError { throw CancellationError() }
            catch { continue }
        }
        await ProviderOfflineReadiness.shared.invalidate(domain)
        return .init(accepted: requested, skipped: targets.count - requested)
    }

    typealias Pending = (message: String, retry: Bool, problem: Bool)

    /// Visit every listed subdirectory even when its parent is not locally available.
    /// An unreadable branch must not turn an otherwise empty folder into a ready one.
    static func walk(_ root: Node, folder: FinderOfflineFolder,
                     children: (Node) async throws -> [Node],
                     observation: (Node) async throws -> Pending?,
                     publish: (FinderOfflineFolder) async -> Void) async throws -> FinderOfflineFolder {
        var result = folder
        var stack = [root]
        var lastPublished = Date()
        while let node = stack.popLast() {
            try Task.checkCancellation()
            let path = node.relative.isEmpty ? root.entry.name : node.relative
            let pending: Pending?
            do { pending = try await observation(node) }
            catch is CancellationError { throw CancellationError() }
            catch { pending = (error.localizedDescription, false, true) }
            if !node.entry.isDirectory {
                result.file(bytes: node.entry.size, available: pending == nil)
            }
            if node.entry.isDirectory {
                if pending != nil { result.waitingDirectories += 1 }
                do {
                    let next = try await children(node)
                    stack.append(contentsOf: next.reversed())
                    if let pending { result.detail(id: node.nearestID.rawValue, targetsParent: node.id == nil, path: path, message: pending.message, retry: pending.retry, problem: pending.problem) }
                } catch is CancellationError { throw CancellationError() }
                catch {
                    result.unreadDirectories += 1
                    result.detail(id: node.nearestID.rawValue, targetsParent: node.id == nil, path: path, message: error.localizedDescription, retry: false, problem: true)
                }
            } else if let pending {
                result.detail(id: node.nearestID.rawValue, targetsParent: node.id == nil, path: path, message: pending.message, retry: pending.retry, problem: pending.problem)
            }
            if Date().timeIntervalSince(lastPublished) >= 0.5 { await publish(result); lastPublished = Date() }
        }
        try Task.checkCancellation()
        return result
    }

    /// Files created locally can remain fully available without a download event. The
    /// system's materialized-set metadata and version flags do not establish offline
    /// readability. Resolve each known item by Finder ID and inspect only its vnode.
    static func onDisk(_ node: Node, id: NSFileProviderItemIdentifier,
                       visibleURL: (NSFileProviderItemIdentifier) async throws -> URL) async throws -> Bool {
        let url: URL
        do { url = try await visibleURL(id) }
        catch let error as NSError where
            (error.domain == NSFileProviderErrorDomain && error.code == NSFileProviderError.noSuchItem.rawValue) ||
            (error.domain == NSCocoaErrorDomain && [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(error.code)) { return false }
        let scope = url.startAccessingSecurityScopedResource()
        defer { if scope { url.stopAccessingSecurityScopedResource() } }
        var state = stat()
        guard lstat(url.path, &state) == 0 else {
            if errno == ENOENT { return false }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard state.st_flags & UInt32(SF_DATALESS) == 0, access(url.path, R_OK) == 0 else { return false }
        if node.entry.isDirectory { return state.st_mode & S_IFMT == S_IFDIR }
        return state.st_mode & S_IFMT == S_IFREG && (node.entry.size.map { $0 == state.st_size } ?? true)
    }
}

extension ProviderService {
    func offlineLocal(refresh: Bool, reply: @escaping (Data?, String?) -> Void) {
        Task {
            do { reply(try JSONEncoder().encode(await ProviderOfflineReadiness.shared.snapshot(domain, refresh: refresh, localOnly: true)), nil) }
            catch { reply(nil, error.localizedDescription) }
        }
    }

    func offlineReadiness(refresh: Bool, reply: @escaping (Data?, String?) -> Void) {
        Task {
            do { reply(try JSONEncoder().encode(await ProviderOfflineReadiness.shared.snapshot(domain, refresh: refresh)), nil) }
            catch { reply(nil, error.localizedDescription) }
        }
    }

    func offlineTarget(folder: String, item: String, retry: Bool, reply: @escaping (String?) -> Void) {
        Task {
            do {
                let account = domain.identifier.rawValue
                let parent = NSFileProviderItemIdentifier(folder), target = NSFileProviderItemIdentifier(item)
                let store = NativeRetentionStore(account: account)
                let index = NativeProviderIndex(account: account)
                guard UUID(uuidString: folder) != nil, UUID(uuidString: item) != nil, store.isPinned(parent),
                      try (parent == target || index.cachedEntry(for: parent)?.entry.isDirectory == true),
                      try index.ancestors(of: target).contains(parent),
                      let manager = NSFileProviderManager(for: domain) else { throw NSFileProviderError(.noSuchItem) }
                if retry {
                    try await manager.requestDownloadForItem(withIdentifier: target)
                    await ProviderOfflineReadiness.shared.invalidate(domain)
                }
                reply(nil)
            } catch { reply(error.localizedDescription) }
        }
    }
}
