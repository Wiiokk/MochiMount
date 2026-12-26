import CryptoKit
import Darwin
import FileProvider
import Foundation

enum NativeRetention {
    static func apply(_ action: String, id: NSFileProviderItemIdentifier, domain: NSFileProviderDomain, until: Date? = nil) async throws {
        guard id != .rootContainer, id != .workingSet, id != .trashContainer, let manager = NSFileProviderManager(for: domain) else {
            throw CocoaError(.featureUnsupported)
        }
        let account = domain.identifier.rawValue
        let store = NativeRetentionStore(account: account)
        let index = NativeProviderIndex(account: account)
        switch action {
        case "keep", "unkeep", "keepUntil", "cancelDeadline":
            let ancestors = try index.ancestors(of: id)
            let entry = try? index.cachedEntry(for: id)?.entry
            if action == "keepUntil" || action == "cancelDeadline" {
                guard let entry, action != "keepUntil" || until != nil else { throw NSFileProviderError(.noSuchItem) }
                try store.setDeadline(id, until: until, name: entry.name, isDirectory: entry.isDirectory)
            } else {
                try store.set(id, pinned: action == "keep", name: entry?.name, isDirectory: entry?.isDirectory)
            }
            await ProviderOfflineReadiness.shared.invalidate(domain)
            if ancestors.count > 1 { try await manager.signalEnumerator(for: ancestors[1]) }
            try await manager.signalEnumerator(for: .workingSet)
            if action == "keep" { try await manager.requestDownloadForItem(withIdentifier: id) }
            if action == "keepUntil" {
                // The eager content policy persists even if this extension exits while the file is being prepared.
                Task { try? await manager.requestDownloadForItem(withIdentifier: id) }
            }
        case "release":
            try await store.release(id, ancestors: index.ancestors(of:),
                                    evict: manager.evictItem(identifier:),
                                    download: { try await manager.requestDownloadForItem(withIdentifier: $0) })
        default: throw CocoaError(.featureUnsupported)
        }
    }

    static func prune(domain: NSFileProviderDomain, maxAgeHours: Int, now: Date = Date()) async {
        guard let manager = NSFileProviderManager(for: domain) else { return }
        let account = domain.identifier.rawValue
        let store = NativeRetentionStore(account: account)
        let index = NativeProviderIndex(account: account)
        for old in (try? store.expiredDeadlines()) ?? [] {
            do {
                try Task.checkCancellation()
                if let entry = try index.cachedEntry(for: .init(old.identifier)) {
                    try await manager.signalEnumerator(for: entry.parent)
                    try await manager.signalEnumerator(for: .workingSet)
                    await ProviderOfflineReadiness.shared.invalidate(domain)
                }
                try store.acknowledgeExpiry(old)
            } catch { continue }
        }
        let pending = manager.enumeratorForPendingItems()
        defer { pending.invalidate() }
        guard let rows = try? await SystemSetPage.all(from: pending), !pending.isMaximumSizeReached,
              let blocked = try? CacheUploadGuard.protectedIDs(ProviderActivity.shared.snapshot(domain)) else { return }
        let pendingIDs = Set(rows.map(\.itemIdentifier))
        await store.prune(before: FinderCacheRetention.cutoff(at: now, maxAgeHours: maxAgeHours), maxAgeHours: FinderCacheRetention.validated(maxAgeHours),
                          ancestors: index.ancestors(of:), visibleURL: manager.getUserVisibleURL(for:), evict: { id in
            let chain = try index.ancestors(of: id)
            guard !chain.contains(where: pendingIDs.contains), store.allowsRelease(chain),
                  blocked.isDisjoint(with: chain.map(\.rawValue)),
                  !ProviderPendingWrites.shared.isBusy(domain: account, items: chain.map(\.rawValue)) else { throw UploadReleaseError.pending }
            try await manager.evictItem(identifier: id)
        }, download: { try await manager.requestDownloadForItem(withIdentifier: $0) })
    }
}

extension ProviderService {
    func cacheDiskUsage(reply: @escaping (Data?, String?) -> Void) {
        let connection = NSXPCConnection.current()
        let work = Task {
            do {
                let usage = try await ProviderCacheDisk.scan(domain: domain) {
                    ProviderPendingWrites.shared.isBusy(domain: self.domain.identifier.rawValue, items: $0)
                }
                if !Task.isCancelled { reply(try JSONEncoder().encode(usage), nil) }
            } catch { if !Task.isCancelled { reply(nil, error.localizedDescription) } }
        }
        connection?.invalidationHandler = { work.cancel() }
    }
    func pinSelection(ticket: String, reply: @escaping (Data?, String?) -> Void) {
        do {
            let account = domain.identifier.rawValue
            let index = NativeProviderIndex(account: account)
            let store = NativeRetentionStore(account: account)
            guard let token = UUID(uuidString: ticket) else { throw NSFileProviderError(.noSuchItem) }
            let items = try index.pinTicketItems(token, consume: false)
            guard let first = items.first, let entry = try index.cachedEntry(for: first)?.entry else { throw NSFileProviderError(.noSuchItem) }
            let until = items.count == 1 ? store.pinSettings(first).until : nil
            reply(try JSONEncoder().encode(FinderPinSelection(count: items.count, firstName: entry.name, currentDeadline: until)), nil)
        } catch { reply(nil, tr("选择已失效，请在访达重新选择要保留的项目。")) }
    }

    func retentionAction(identifier: String, action: String, reply: @escaping (String?) -> Void) {
        Task {
            do {
                if action.hasPrefix("keepUntil/"), let ticket = UUID(uuidString: identifier),
                   let instant = Double(action.dropFirst("keepUntil/".count)), instant.isFinite {
                    let until = Date(timeIntervalSince1970: instant)
                    guard until > Date() else { throw NSError(domain: "MochiMount.Retention", code: 2, userInfo: [NSLocalizedDescriptionKey: tr("请选择今天或之后的保留日期。")]) }
                    let items = try NativeProviderIndex(account: domain.identifier.rawValue).pinTicketItems(ticket, consume: true)
                    var errors: [String] = []
                    for item in items {
                        do { try await NativeRetention.apply("keepUntil", id: item, domain: domain, until: until) }
                        catch { errors.append(error.localizedDescription) }
                    }
                    if let first = errors.first { reply(tr("已处理 \(items.count - errors.count)/\(items.count) 项。\(first)")); return }
                } else {
                    try await NativeRetention.apply(action, id: .init(identifier), domain: domain)
                }
                reply(nil)
            }
            catch { reply(error.localizedDescription) }
        }
    }
    func maintainRetention(reply: @escaping (String?) -> Void) {
        maintainRetention(maxAgeHours: FinderCacheRetention.defaultHours, reply: reply)
    }
    func maintainRetention(maxAgeHours: Int, reply: @escaping (String?) -> Void) {
        maintainRetention(maxAgeHours: maxAgeHours, reserveGiB: 0, reply: reply)
    }
    func maintainRetention(maxAgeHours: Int, reserveGiB: Int, reply: @escaping (String?) -> Void) {
        let connection = NSXPCConnection.current()
        // Cloud readback can outlive this short local-maintenance XPC request. Its worker
        // uses a separate cross-process lease, persists each step and rechecks credentials.
        Task(priority: .background) { try? await expireTrash() }
        let work = Task {
            await NativeRetention.prune(domain: domain, maxAgeHours: maxAgeHours)
            do {
                let account = domain.identifier.rawValue
                let policy = try NativeRetentionStore(account: account).storagePolicy()
                if !Task.isCancelled, CacheDiskPressure.validated(reserveGiB) > 0 || policy.budget != nil,
                   let manager = NSFileProviderManager(for: domain),
                   let root = try? await manager.getUserVisibleURL(for: .rootContainer) {
                    let scope = root.startAccessingSecurityScopedResource()
                    defer { if scope { root.stopAccessingSecurityScopedResource() } }
                    if let free = CacheDiskPressure.available(at: root), free < CacheDiskPressure.bytes(reserveGiB) || policy.budget != nil {
                        _ = try await ProviderCacheDisk.scan(domain: domain, reserveGiB: reserveGiB, maintain: true) {
                            ProviderPendingWrites.shared.isBusy(domain: account, items: $0)
                        }
                    }
                }
                if !Task.isCancelled { reply(nil) }
            } catch { if !Task.isCancelled { reply(error.localizedDescription) } }
        }
        connection?.invalidationHandler = { work.cancel() }
    }
}

extension NativeProvider: NSFileProviderCustomAction {
    func performAction(identifier actionIdentifier: NSFileProviderExtensionActionIdentifier,
                       onItemsWithIdentifiers itemIdentifiers: [NSFileProviderItemIdentifier],
                       completionHandler: @escaping (Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: Int64(itemIdentifiers.count))
        let task = Task {
            do {
                let prefix = "app.kcloudplus."
                guard actionIdentifier.rawValue.hasPrefix(prefix) else { throw CocoaError(.featureUnsupported) }
                let action = String(actionIdentifier.rawValue.dropFirst(prefix.count))
                if ["verifyCloudFile", "watchFolder", "scanFolder", "copyPath", "fileInfo"].contains(action) {
                    guard itemIdentifiers.count == 1, let id = itemIdentifiers.first else { throw CocoaError(.featureUnsupported) }
                    let purpose = action == "verifyCloudFile" ? "verify" : action.lowercased()
                    let ticket = try index.issueVerification(for: id, purpose: purpose)
                    try Task.checkCancellation()
                    try await openVerificationWindow(ticket, purpose: purpose)
                    progress.completedUnitCount = progress.totalUnitCount
                    completionHandler(nil)
                    return
                }
                if action == "protectDeletes" {
                    guard !itemIdentifiers.isEmpty, try !isReadOnly() else { throw ProviderWriteError.readOnly }
                    let c = try credentials()
                    for id in itemIdentifiers {
                        try Task.checkCancellation()
                        let url = try self.url(for: id, using: c)
                        let folder = try await ProviderDAVWrites.require(url, c)
                        try await ProtectedTrash(providerCredentials: c).protect(folder, item: id.rawValue)
                        progress.completedUnitCount += 1
                    }
                    completionHandler(nil)
                    return
                }
                if action == "keepUntil" {
                    let ticket = try index.issuePinTicket(itemIdentifiers)
                    try await openHostAction(FinderVerificationTarget.launchURL(ticket: ticket, purpose: "keep-until"))
                    progress.completedUnitCount = progress.totalUnitCount
                    completionHandler(nil)
                    return
                }
                if let archive = BandizipArchive(rawValue: action) {
                    guard try !isReadOnly() else { throw CocoaError(.fileWriteNoPermission) }
                    try Task.checkCancellation()
                    try await archive.run(itemIdentifiers, in: domain, index: index)
                    progress.completedUnitCount = progress.totalUnitCount
                    completionHandler(nil)
                    return
                }
                for item in itemIdentifiers {
                    try Task.checkCancellation()
                    try await NativeRetention.apply(action, id: item, domain: domain)
                    progress.completedUnitCount += 1
                }
                completionHandler(nil)
            } catch { completionHandler(error) }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }
}


extension ProviderService {
    func cacheTool(request: Data, reply: @escaping (Data?, String?) -> Void) {
        let connection = NSXPCConnection.current()
        let worker = Task {
            do {
                let input = try JSONDecoder().decode(CacheToolRequest.self, from: request)
                let response: CacheToolResult
                do { response = try await CacheOperations.run(input, in: domain) }
                catch CacheReadFailure.permission where input.action == .release && input.row?.inspectorIdentity != nil {
                    response = .init(needsReadPermission: true)
                }
                if !Task.isCancelled { reply(try JSONEncoder().encode(response), nil) }
            } catch { if !Task.isCancelled { reply(nil, error.localizedDescription) } }
        }
        connection?.invalidationHandler = { worker.cancel() }
    }
}

private enum CacheOperations {
    static func run(_ input: CacheToolRequest, in domain: NSFileProviderDomain) async throws -> CacheToolResult {
        let account = domain.identifier.rawValue
        let index = NativeProviderIndex(account: account)
        let store = NativeRetentionStore(account: account)
        guard let manager = NSFileProviderManager(for: domain) else { throw NSFileProviderError(.providerNotFound) }
        switch input.action {
        case .smart:
            guard input.smart?.valid != false else { throw CocoaError(.featureUnsupported) }
            return try .init(policy: store.updateStoragePolicy { $0.smart = input.smart })
        case .inspect, .retain, .unpin:
            return try await inspect(input, index: index, store: store, domain: domain, manager: manager)
        case .limit:
            guard let limit = input.limit, FinderCachePolicy.limits.contains(limit) else { throw CocoaError(.featureUnsupported) }
            return try .init(policy: store.updateStoragePolicy { $0.limitGiB = limit })
        case .include, .exclude:
            guard let folder = input.folder, UUID(uuidString: folder) != nil else { throw NSFileProviderError(.noSuchItem) }
            if input.action == .include {
                return try .init(policy: store.updateStoragePolicy { $0.exclusions[folder] = nil })
            }
            let id = NSFileProviderItemIdentifier(folder)
            guard try index.cachedEntry(for: id)?.entry.isDirectory == true else { throw NSFileProviderError(.noSuchItem) }
            let root = try await manager.getUserVisibleURL(for: .rootContainer).standardizedFileURL.pathComponents
            let path = try await manager.getUserVisibleURL(for: id).standardizedFileURL.pathComponents
            guard path.starts(with: root), path.count > root.count else { throw NSFileProviderError(.noSuchItem) }
            return try .init(policy: store.updateStoragePolicy { $0.exclusions[folder] = path.dropFirst(root.count).joined(separator: "/") })
        case .fill:
            return try await OfflineTree.requestDownloads(input, domain: domain, manager: manager)
        case .digest, .release: break
        }
        guard let row = input.row, UUID(uuidString: row.id) != nil else { throw NSFileProviderError(.noSuchItem) }
        let item = NSFileProviderItemIdentifier(row.id)
        let domainRoot = try await manager.getUserVisibleURL(for: .rootContainer)
        let rootAccess = domainRoot.startAccessingSecurityScopedResource()
        defer { if rootAccess { domainRoot.stopAccessingSecurityScopedResource() } }
        let root = domainRoot.standardizedFileURL.pathComponents
        let url = try await manager.getUserVisibleURL(for: item)
        let authorized = try CacheReadProof.authorization(input.readBookmark, for: url)
        let authorizedScope = authorized?.startAccessingSecurityScopedResource() == true
        defer { if authorizedScope { authorized?.stopAccessingSecurityScopedResource() } }
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        let chain = try index.ancestors(of: item)
        var checkedRow = row
        func validate(refreshBeforeRead: Bool = false) throws {
            try Task.checkCancellation()
            guard url.standardizedFileURL.pathComponents == root + row.path,
                  Array(chain.dropFirst().dropLast().reversed().map(\.rawValue)) == row.parents,
                  try index.ancestors(of: item) == chain else { throw CacheReadFailure.changed }
            guard !ProviderPendingWrites.shared.isBusy(domain: account, items: chain.map(\.rawValue)) else {
                throw ProviderUploadCopies.blocked(tr("这个文件或上级目录正在写入。"))
            }
            guard input.action == .digest || (row.selectable && store.allowsRelease(chain)) else {
                throw ProviderUploadCopies.blocked(tr("文件或上级目录仍受保留策略保护。"))
            }
            checkedRow = try CacheReadProof.checked(checkedRow, at: url, refreshBeforeRead: refreshBeforeRead)
        }
        try validate(refreshBeforeRead: true)
        if input.action == .release { try await ProviderUploadCopies.requireSynced(manager, item: item, chain: chain, phase: .preflight) }
        try validate(refreshBeforeRead: true)
        let proof = try CacheReadProof.read(&checkedRow, at: url)
        try validate()
        if input.action == .digest { return .init(digest: proof.hex) }

        // The cached row is not evidence of a successful upload. Fetch the current
        // cloud version independently, then check all gates once more before eviction.
        let login = try NativeProviderVault.read(domain: account)
        let remote = try index.url(for: item, endpoint: login.endpoint)
        let credentials = DAVAccessCredentials(endpoint: login.endpoint, username: login.username, password: login.password, connectionID: account)
        let entry = try await ProviderDAVWrites.require(remote, credentials)
        let receipt = UploadConfirmation(name: entry.name, bytes: proof.bytes, confirmedAt: Date(), etag: entry.etag, modifiedAt: entry.modifiedAt)
        let check = try UploadReleaseVerification(remote: remote, credentials: credentials, receipt: receipt, fingerprint: proof)
        try await check.verifyCloud()
        try await ProviderUploadCopies.requireSynced(manager, item: item, chain: chain, phase: .readBack(proof, try index.uploadBaseline(for: item)?.fingerprint))
        _ = try await check.currentVersion()
        do { try validate() }
        catch CacheReadFailure.metadataChanged {
            // Finder may finish applying its new content policy while DAV is
            // responding. Re-read every byte before accepting a new ctime.
            try validate(refreshBeforeRead: true)
            guard try CacheReadProof.read(&checkedRow, at: url) == proof else { throw CacheReadFailure.changed }
            try await ProviderUploadCopies.requireSynced(manager, item: item, chain: chain, phase: .readBack(proof, try index.uploadBaseline(for: item)?.fingerprint))
            _ = try await check.currentVersion()
            try validate()
        }
        let active = try NativeProviderVault.read(domain: account)
        guard active.username == login.username, active.endpoint == login.endpoint,
              try index.url(for: item, endpoint: login.endpoint) == remote,
              try await manager.getUserVisibleURL(for: item).standardizedFileURL == url.standardizedFileURL else {
            throw UploadReleaseError.versionChanged
        }
        try validate()
        let blocked = try CacheUploadGuard.protectedIDs(ProviderActivity.shared.snapshot(domain))
        guard blocked.isDisjoint(with: chain.map(\.rawValue)) else { throw ProviderUploadCopies.blocked(tr("此文件或上级目录有未解决的上传记录。")) }
        try await store.release(item, ancestors: index.ancestors(of:), evict: manager.evictItem(identifier:),
                                download: { try await manager.requestDownloadForItem(withIdentifier: $0) })
        var after = stat()
        let released = lstat(url.path, &after) == 0 && after.st_flags & UInt32(SF_DATALESS) != 0
        return .init(released: released)
    }

}

enum CacheReadFailure: LocalizedError, Equatable {
    case permission, missing, changed, metadataChanged, unavailable
    static func posix(_ code: Int32) -> Self {
        switch code {
        case EACCES, EPERM: return .permission
        case ENOENT, ESTALE: return .missing
        case ELOOP: return .changed
        default: return .unavailable
        }
    }
    var errorDescription: String? {
        switch self {
        case .permission: return tr("访达扩展没有读取本机文件的权限，已保留副本。")
        case .missing: return tr("访达中的文件已移走或不可用，请刷新文件信息。")
        case .changed: return tr("文件已变更或不再是原来的下载副本，请刷新后再试。")
        case .metadataChanged: return tr("文件属性仍在变化。请等访达同步完成再试，已保留副本。")
        case .unavailable: return tr("无法读取下载副本，已保留文件。请检查本机磁盘与访达状态。")
        }
    }
}

enum CacheReadProof {
    static func authorization(_ bookmark: Data?, for expected: URL) throws -> URL? {
        guard let bookmark else { return nil }
        var stale = false
        guard let selected = try? URL(resolvingBookmarkData: bookmark,
            options: [.withoutUI, .withoutMounting, .withoutImplicitStartAccessing], relativeTo: nil,
            bookmarkDataIsStale: &stale), !stale, selected.isFileURL,
            selected.standardizedFileURL.pathComponents == expected.standardizedFileURL.pathComponents else {
            throw CacheReadFailure.permission
        }
        return selected
    }

    static func checked(_ row: CacheResident, at url: URL, refreshBeforeRead: Bool = false) throws -> CacheResident {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw CacheReadFailure.posix(errno) }
        return try checked(row, info: info, refreshBeforeRead: refreshBeforeRead)
    }

    static func checked(_ row: CacheResident, info: stat, refreshBeforeRead: Bool) throws -> CacheResident {
        if row.matches(info), row.inspectorIdentity == nil || row.sameInspectorFile(info) { return row }
        guard row.sameInspectorFile(info) else { throw CacheReadFailure.changed }
        guard refreshBeforeRead else { throw CacheReadFailure.metadataChanged }
        return .init(id: row.id, path: row.path, parents: row.parents, bytes: row.bytes,
                     logical: row.logical, accessed: row.accessed, state: row.state, reason: row.reason,
                     token: CacheResident.stamp(info), inspectorIdentity: row.inspectorIdentity)
    }

    static func read(_ row: inout CacheResident, at url: URL) throws -> UploadFingerprint {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CacheReadFailure.posix(errno) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        for attempt in 0...1 {
            guard fstat(fd, &info) == 0 else { throw CacheReadFailure.posix(errno) }
            row = try checked(row, info: info, refreshBeforeRead: true)
            do {
                _ = try checked(row, at: url)
                if attempt > 0 { try handle.seek(toOffset: 0) }
                let proof = try ManagedUpload.fingerprint(handle)
                guard proof.bytes == row.logical else { throw CacheReadFailure.changed }
                guard fstat(fd, &info) == 0 else { throw CacheReadFailure.posix(errno) }
                _ = try checked(row, info: info, refreshBeforeRead: false)
                _ = try checked(row, at: url)
                return proof
            } catch CacheReadFailure.metadataChanged where attempt == 0 { continue }
            catch let error as CocoaError where error.code == .fileReadNoPermission { throw CacheReadFailure.permission }
        }
        throw CacheReadFailure.metadataChanged
    }
}

private extension CacheOperations {
    static func inspect(_ request: CacheToolRequest, index: NativeProviderIndex, store: NativeRetentionStore,
                        domain: NSFileProviderDomain, manager: NSFileProviderManager) async throws -> CacheToolResult {
        guard let key = request.folder, UUID(uuidString: key) != nil, let expected = request.expectedPath, !expected.isEmpty
        else { throw NSFileProviderError(.noSuchItem) }
        let item = NSFileProviderItemIdentifier(key)
        let account = domain.identifier.rawValue
        let root = try await manager.getUserVisibleURL(for: .rootContainer).standardizedFileURL.pathComponents
        let url = try await manager.getUserVisibleURL(for: item)
        let scope = url.startAccessingSecurityScopedResource()
        defer { if scope { url.stopAccessingSecurityScopedResource() } }
        let endpoint = try NativeProviderVault.read(domain: account).endpoint
        func validate() throws {
            try Task.checkCancellation()
            let remote = try index.url(for: item, endpoint: endpoint)
            guard url.standardizedFileURL.pathComponents == root + expected,
                  remote.pathComponents == endpoint.pathComponents + expected else { throw NSFileProviderError(.noSuchItem) }
        }
        try validate()
        guard let entry = try index.cachedEntry(for: item)?.entry else { throw NSFileProviderError(.noSuchItem) }
        if request.action != .inspect {
            try await NativeRetention.apply(request.action == .retain ? "keep" : "unkeep", id: item, domain: domain)
            try validate()
        }
        let chain = try index.ancestors(of: item)
        let pins = try store.readinessPins(includeFiles: true)
        let policy = try store.storagePolicy()
        let excluded = policy.excludes(chain.map(\.rawValue))
        let own = pins.first { $0.identifier == key }
        let parents = chain.dropFirst().map(\.rawValue)
        let inherited = pins.contains { parents.contains($0.identifier) }
        let usage = try store.recentUsage(item)
        var local: Bool?
        var bytes: Int64?
        var row: CacheResident?
        var access = usage.last
        var info = stat()
        if !entry.isDirectory, lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG {
            let downloaded = (info.st_flags & UInt32(SF_DATALESS)) == 0
            local = downloaded
            if downloaded {
                let allocated = max(0, Int64(info.st_blocks)) * 512
                bytes = allocated
                let last = store.pressureFile(item, info: info).accessed
                access = last
                if own == nil, !inherited, !excluded, info.st_nlink == 1, info.st_size == entry.size,
                   !ProviderPendingWrites.shared.isBusy(domain: account, items: chain.map(\.rawValue)),
                   let blocked = try? CacheUploadGuard.protectedIDs(ProviderActivity.shared.snapshot(domain)),
                   blocked.isDisjoint(with: chain.map(\.rawValue)) {
                    row = CacheResident(id: key, path: expected, parents: Array(parents.dropLast().reversed()),
                        bytes: allocated, logical: info.st_size, accessed: last, state: .candidate, reason: nil, token: CacheResident.stamp(info),
                        inspectorIdentity: CacheResident.identity(info))
                }
            }
        }
        return .init(inspector: .init(path: expected, directory: entry.isDirectory, size: entry.size, modified: entry.modifiedAt,
            local: local, allocated: bytes, accessed: access, permanent: own?.pinned == true, until: own?.keepUntil,
            inherited: inherited, excluded: excluded, recentUses: usage.count, cachedRow: row, smart: policy.smart))
    }
}
