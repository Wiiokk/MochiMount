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
        await store.prune(before: FinderCacheRetention.cutoff(at: now, maxAgeHours: maxAgeHours),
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
        } catch { reply(nil, "选择已失效，请在访达重新选择要保留的项目。") }
    }

    func retentionAction(identifier: String, action: String, reply: @escaping (String?) -> Void) {
        Task {
            do {
                if action.hasPrefix("keepUntil/"), let ticket = UUID(uuidString: identifier),
                   let instant = Double(action.dropFirst("keepUntil/".count)), instant.isFinite {
                    let until = Date(timeIntervalSince1970: instant)
                    guard until > Date() else { throw NSError(domain: "MochiMount.Retention", code: 2, userInfo: [NSLocalizedDescriptionKey: "请选择今天或之后的保留日期。"]) }
                    let items = try NativeProviderIndex(account: domain.identifier.rawValue).pinTicketItems(ticket, consume: true)
                    var errors: [String] = []
                    for item in items {
                        do { try await NativeRetention.apply("keepUntil", id: item, domain: domain, until: until) }
                        catch { errors.append(error.localizedDescription) }
                    }
                    if let first = errors.first { reply("已处理 \(items.count - errors.count)/\(items.count) 项。\(first)"); return }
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
                if ["verifyCloudFile", "watchFolder", "scanFolder", "copyPath"].contains(action) {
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
                let response = try await CacheOperations.run(input, in: domain)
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
        let root = try await manager.getUserVisibleURL(for: .rootContainer).standardizedFileURL.pathComponents
        let url = try await manager.getUserVisibleURL(for: item)
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        let chain = try index.ancestors(of: item)
        func validate() throws {
            try Task.checkCancellation()
            guard url.standardizedFileURL.pathComponents == root + row.path,
                  Array(chain.dropFirst().dropLast().reversed().map(\.rawValue)) == row.parents,
                  try index.ancestors(of: item) == chain,
                  !ProviderPendingWrites.shared.isBusy(domain: account, items: chain.map(\.rawValue)),
                  input.action == .digest || (row.selectable && store.allowsRelease(chain)) else { throw UploadReleaseError.pending }
            var info = stat()
            guard lstat(url.path, &info) == 0, row.matches(info) else { throw UploadReleaseError.localMismatch }
        }
        try validate()
        if input.action == .release { try await ProviderUploadCopies.requireSynced(manager, item: item, chain: chain) }
        try validate()
        let proof = try fingerprint(row, at: url)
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
        try await ProviderUploadCopies.requireSynced(manager, item: item, chain: chain)
        _ = try await check.currentVersion()
        let active = try NativeProviderVault.read(domain: account)
        guard active.username == login.username, active.endpoint == login.endpoint,
              try index.url(for: item, endpoint: login.endpoint) == remote,
              try await manager.getUserVisibleURL(for: item).standardizedFileURL == url.standardizedFileURL else {
            throw UploadReleaseError.versionChanged
        }
        try validate()
        let blocked = try CacheUploadGuard.protectedIDs(ProviderActivity.shared.snapshot(domain))
        guard blocked.isDisjoint(with: chain.map(\.rawValue)) else { throw UploadReleaseError.pending }
        try await store.release(item, ancestors: index.ancestors(of:), evict: manager.evictItem(identifier:),
                                download: { try await manager.requestDownloadForItem(withIdentifier: $0) })
        var after = stat()
        let released = lstat(url.path, &after) == 0 && after.st_flags & UInt32(SF_DATALESS) != 0
        return .init(released: released)
    }

    static func fingerprint(_ row: CacheResident, at url: URL) throws -> UploadFingerprint {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw UploadReleaseError.localMismatch }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, row.matches(info) else { throw UploadReleaseError.localMismatch }
        let proof = try ManagedUpload.fingerprint(handle)
        guard proof.bytes == row.logical, fstat(fd, &info) == 0, row.matches(info) else { throw UploadReleaseError.localMismatch }
        return proof
    }
}
