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
        scans.removeValue(forKey: domain.identifier.rawValue)?.task?.cancel()
    }

    func snapshot(_ domain: NSFileProviderDomain, refresh: Bool) -> FinderOfflineSnapshot {
        let key = domain.identifier.rawValue
        if let current = scans[key] {
            if current.snapshot.scanning { return current.snapshot }
            let interval: TimeInterval = current.snapshot.error == nil && current.snapshot.folders.allSatisfy(\.isReady) ? 60 : 12
            if !refresh, let date = current.snapshot.checkedAt, Date().timeIntervalSince(date) < interval { return current.snapshot }
        }
        var scan = Scan()
        let generation = scan.generation
        scan.task = Task {
            do {
                try await OfflineTree.scan(domain) { [weak self] folders in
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

    static func scan(_ domain: NSFileProviderDomain, publish: ([FinderOfflineFolder]) async -> Void) async throws {
        let account = domain.identifier.rawValue
        let store = NativeRetentionStore(account: account)
        let index = NativeProviderIndex(account: account)
        let pins = try store.readinessPins()
        var folders: [FinderOfflineFolder] = []
        for pin in pins {
            try Task.checkCancellation()
            let known = try index.cachedEntry(for: .init(pin.identifier))
            if known?.entry.isDirectory == false { continue }
            folders.append(FinderOfflineFolder(id: pin.identifier, name: known?.entry.name ?? pin.name ?? "原保留文件夹",
                                               keepUntil: pin.pinned ? nil : pin.keepUntil))
        }
        folders.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        await publish(folders)
        guard !folders.isEmpty else { return }
        guard let manager = NSFileProviderManager(for: domain) else { throw NSFileProviderError(.providerNotFound) }
        let login = try NativeProviderVault.read(domain: account)
        let data = try ProviderActivity.shared.snapshot(domain)
        let transfers = try JSONDecoder().decode([Transfer].self, from: data)
        var latest: [String: Transfer] = [:]
        for transfer in transfers where transfer.direction == "download" {
            if let id = transfer.itemID, latest[id] == nil { latest[id] = transfer }
        }

        for offset in folders.indices {
            try Task.checkCancellation()
            let id = NSFileProviderItemIdentifier(folders[offset].id)
            do {
                let url = try index.url(for: id, endpoint: login.endpoint)
                let root = DAVEntry(url: url, name: folders[offset].name, isDirectory: true, size: nil, createdAt: nil, modifiedAt: nil, etag: nil)
                let start = Node(id: id, nearestID: id, entry: root, relative: "")
                folders[offset] = try await walk(start, folder: folders[offset], children: { node in
                    let entries = try await DAVFiles.list(endpoint: login.endpoint, username: login.username, password: login.password,
                                                          directory: node.entry.url, timeout: 20, requireComplete: true)
                    let known = try node.id.map { try index.offlineChildIDs(in: node.entry.url, parent: $0, endpoint: login.endpoint) } ?? [:]
                    return entries.map { entry in
                        let child = known[entry.name]
                        return Node(id: child, nearestID: child ?? node.nearestID, entry: entry,
                                    relative: node.relative.isEmpty ? entry.name : node.relative + "/" + entry.name)
                    }
                }, observation: { node in
                    guard let id = node.id else { return ("等待访达识别此项目，可在上级文件夹查看。", false, false) }
                    if try await onDisk(node, id: id, visibleURL: manager.getUserVisibleURL(for:)) { return nil }
                    if node.entry.isDirectory { return ("等待访达保留目录", true, false) }
                    let transfer = latest[id.rawValue]
                    let failed = transfer?.state == "failed" && transfer?.resolvedBy == nil
                    let message = failed ? (transfer?.message ?? "下载失败") :
                        (transfer?.state == "running" ? "正在下载" : "等待访达下载")
                    return (message, transfer?.state != "running", failed)
                }, publish: { partial in
                    folders[offset] = partial
                    await publish(folders)
                })
                // A rename/move during a traversal invalidates its path-based DAV observations.
                guard try index.url(for: id, endpoint: login.endpoint) == url else { throw DAVFileError.stale }
            } catch is CancellationError { throw CancellationError() }
            catch {
                folders[offset].unreadDirectories += 1
                folders[offset].detail(id: id.rawValue, path: folders[offset].name, message: error.localizedDescription, retry: false, problem: true)
            }
            folders[offset].finished = true
            await publish(folders)
        }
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
        guard state.st_flags & UInt32(SF_DATALESS) == 0 else { return false }
        if node.entry.isDirectory { return state.st_mode & S_IFMT == S_IFDIR }
        return state.st_mode & S_IFMT == S_IFREG && (node.entry.size.map { $0 == state.st_size } ?? true)
    }
}

extension ProviderService {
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
                      try index.cachedEntry(for: parent)?.entry.isDirectory == true,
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
