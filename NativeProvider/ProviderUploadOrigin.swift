import Darwin
import FileProvider
import Foundation

/// The contents URL belongs to File Provider and is a clone. Only the user-visible
/// vnode can tell us whether the user removed the source while that clone is uploading.
private final class FinderUploadVnode: @unchecked Sendable {
    let source: DispatchSourceFileSystemObject
    private let parentCheck: DispatchSourceTimer
    private let itemFD: Int32
    private let rootFD: Int32

    init?(file: URL, root: URL, scopes: [URL], departed: @escaping @Sendable () -> Void) {
        let granted = scopes.filter { $0.startAccessingSecurityScopedResource() }
        let item = open(file.path, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
        let directory = open(root.path, O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
        var info = stat()
        guard item >= 0, directory >= 0, fstat(item, &info) == 0, [(S_IFREG), (S_IFDIR)].contains(info.st_mode & S_IFMT) else {
            if item >= 0 { close(item) }
            if directory >= 0 { close(directory) }
            granted.forEach { $0.stopAccessingSecurityScopedResource() }
            return nil
        }
        itemFD = item
        rootFD = directory
        let queue = DispatchQueue.global(qos: .utility)
        source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: item, eventMask: [.delete, .rename], queue: queue)
        parentCheck = DispatchSource.makeTimerSource(queue: queue)
        let check: @Sendable () -> Void = { [weak self] in
            if self?.hasLeftDomain() == true { departed() }
        }
        source.setEventHandler(handler: check)
        // Moving an ancestor need not send NOTE_RENAME to each open child vnode.
        parentCheck.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1), leeway: .milliseconds(100))
        parentCheck.setEventHandler(handler: check)
        source.setCancelHandler {
            close(item)
            close(directory)
            granted.forEach { $0.stopAccessingSecurityScopedResource() }
        }
        source.activate()
        parentCheck.activate()
    }

    deinit { parentCheck.cancel(); source.cancel() }

    private func path(_ descriptor: Int32) -> String? {
        var result = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        return fcntl(descriptor, F_GETPATH, &result) == 0 ? String(validatingUTF8: result) : nil
    }

    func hasLeftDomain() -> Bool {
        var info = stat()
        guard fstat(itemFD, &info) == 0 else { return false }
        if info.st_nlink == 0 { return true }
        guard let item = path(itemFD), let root = path(rootFD) else { return false }
        return !item.hasPrefix(root + "/")
    }
}

final class ProviderUploadOrigin: @unchecked Sendable {
    struct Receipt: Sendable {
        let id: String
        let version: Data
    }
    private let lock = NSLock()
    private var vnode: FinderUploadVnode?
    private var cancelled = false
    private var committing = false
    private var cancelTask: (@Sendable () -> Void)?
    private var completed = false
    private var receipt: Receipt?
    private var waiters: [CheckedContinuation<Receipt?, Never>] = []

    func watch(domain: NSFileProviderDomain, parent: NSFileProviderItemIdentifier, name: String) async {
        guard let manager = NSFileProviderManager(for: domain),
              let root = try? await manager.getUserVisibleURL(for: .rootContainer) else { return }
        let directory: URL
        if parent == .rootContainer { directory = root }
        else if let url = try? await manager.getUserVisibleURL(for: parent) { directory = url }
        else { return }
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { return }
        watch(file: directory.appendingPathComponent(name), root: root, scopes: parent == .rootContainer ? [root] : [root, directory])
    }

    func watch(file: URL, root: URL, scopes: [URL] = []) {
        let observed = FinderUploadVnode(file: file, root: root, scopes: scopes) { [weak self] in self?.cancel() }
        lock.withLock { vnode = observed }
        if observed?.hasLeftDomain() == true { cancel() }
    }

    func attach(_ cancel: @escaping @Sendable () -> Void) {
        let wasCancelled = lock.withLock {
            if !committing { cancelTask = cancel }
            return cancelled
        }
        if wasCancelled { cancel() }
    }

    func cancel() {
        let stop = lock.withLock { () -> (@Sendable () -> Void)? in
            guard !committing else { return nil }
            cancelled = true
            return cancelTask
        }
        stop?()
    }

    var departed: Bool { lock.withLock { vnode?.hasLeftDomain() == true } }

    func beginCommit() throws {
        try lock.withLock {
            guard !cancelled, !Task.isCancelled, vnode?.hasLeftDomain() != true else { throw CancellationError() }
            // A MOVE already sent to WebDAV can succeed despite cancellation. Finish the
            // receipt so Finder can issue a versioned delete using the committed item's ID.
            committing = true
            cancelTask = nil
        }
    }

    func recordReceipt(id: String, version: Data) {
        lock.withLock { if committing { receipt = Receipt(id: id, version: version) } }
    }

    func completion() async -> Receipt? {
        await withCheckedContinuation { continuation in
            lock.withLock {
                if completed { continuation.resume(returning: receipt) } else { waiters.append(continuation) }
            }
        }
    }

    func finish() {
        lock.withLock {
            committing = true
            completed = true
            cancelTask = nil
            vnode = nil
            for waiter in waiters { waiter.resume(returning: receipt) }
            waiters.removeAll()
        }
    }
}

/// File Provider may issue a deletion while the content request is still unwinding.
/// Pending imports have a system template ID until our create completion delivers its stable ID.
final class ProviderPendingWrites: @unchecked Sendable {
    static let shared = ProviderPendingWrites()
    struct Key: Hashable { let domain: String; let item: String }
    private let lock = NSLock()
    private var writes: [Key: [ObjectIdentifier: ProviderUploadOrigin]] = [:]
    private var deletes: [Key: Int] = [:]
    private var inFlight: [String: Int] = [:]
    private var revoking: Set<String> = []

    // The UI sees a delayed snapshot. Serialize admission of Finder requests
    // and revocation in the process that actually holds the domain login.
    func beginOperation(_ domain: String) -> Bool {
        lock.withLock {
            guard !revoking.contains(domain) else { return false }
            inFlight[domain, default: 0] += 1
            return true
        }
    }

    func endOperation(_ domain: String) {
        lock.withLock {
            if let count = inFlight[domain], count > 1 { inFlight[domain] = count - 1 }
            else { inFlight.removeValue(forKey: domain) }
        }
    }

    func beginRevoke(_ domain: String) -> Bool {
        lock.withLock {
            guard inFlight[domain] == nil, !writes.keys.contains(where: { $0.domain == domain }),
                  !deletes.keys.contains(where: { $0.domain == domain }) else { return false }
            return revoking.insert(domain).inserted
        }
    }

    func endRevoke(_ domain: String) {
        _ = lock.withLock { revoking.remove(domain) }
    }

    @discardableResult
    func insert(_ write: ProviderUploadOrigin, for key: Key, onlyIfIdle: Bool = false) -> Bool {
        let result: (registered: Bool, deleting: Bool) = lock.withLock {
            if onlyIfIdle && writes[key]?.isEmpty == false { return (false, false) }
            writes[key, default: [:]][ObjectIdentifier(write)] = write
            return (true, deletes[key] != nil)
        }
        if result.deleting { write.cancel() }
        return result.registered
    }

    func remove(_ write: ProviderUploadOrigin, for key: Key) {
        write.finish()
        lock.withLock {
            writes[key]?.removeValue(forKey: ObjectIdentifier(write))
            if writes[key]?.isEmpty == true { writes.removeValue(forKey: key) }
        }
    }

    func isBusy(domain: String, items: [String]) -> Bool {
        lock.withLock {
            items.contains { item in
                let key = Key(domain: domain, item: item)
                return writes[key] != nil || deletes[key] != nil
            }
        }
    }

    func beginDelete(_ key: Key) async -> [ProviderUploadOrigin.Receipt] {
        let active = lock.withLock {
            deletes[key, default: 0] += 1
            return writes[key].map { Array($0.values) } ?? []
        }
        active.forEach { $0.cancel() }
        var receipts: [ProviderUploadOrigin.Receipt] = []
        for write in active {
            if let saved = await write.completion() { receipts.append(saved) }
        }
        return receipts
    }

    func endDelete(_ key: Key) {
        lock.withLock {
            if let count = deletes[key], count > 1 { deletes[key] = count - 1 }
            else { deletes.removeValue(forKey: key) }
        }
    }
}
