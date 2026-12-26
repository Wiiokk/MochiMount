import AppKit
import Darwin
import FileProvider
import Foundation

extension ProviderService {
    func verificationTarget(ticket: String, reply: @escaping (Data?, String?) -> Void) {
        do {
            guard let id = UUID(uuidString: ticket) else { throw CocoaError(.fileReadInvalidFileName) }
            let account = domain.identifier.rawValue
            let endpoint = try NativeProviderVault.read(domain: account).endpoint
            let target = try NativeProviderIndex(account: account).consumeVerification(id, endpoint: endpoint)
            reply(try JSONEncoder().encode(target), nil)
        } catch { reply(nil, tr("找不到本次校验请求，请在访达中重新选择文件。")) }
    }

    func conflictLocations(identifier: String, reply: @escaping (Data?, String?) -> Void) {
        do {
            guard let id = UUID(uuidString: identifier),
                  let items = try ProviderActivity.shared.conflictItems(domain, id: id) else {
                reply(nil, tr("找不到与这条问题记录对应的两个文件。"))
                return
            }
            let account = domain.identifier.rawValue
            let endpoint = try NativeProviderVault.read(domain: account).endpoint
            let index = NativeProviderIndex(account: account)
            func locate(_ id: NSFileProviderItemIdentifier) throws -> URL? {
                guard let node = try index.cachedEntry(for: id), !node.entry.isDirectory else { return nil }
                return try index.url(for: id, endpoint: endpoint)
            }
            let paths = try ConflictLocations(original: locate(items.original), copy: locate(items.copy))
            reply(try JSONEncoder().encode(paths), nil)
        } catch { reply(nil, error.localizedDescription) }
    }

    func uploadCloudCheck(identifier: String, reply: @escaping (Data?, String?) -> Void) {
        let work = Task {
            do {
                guard let id = UUID(uuidString: identifier),
                      let target = try ProviderActivity.shared.uploadTargets(domain, ids: [id])[id] else {
                    reply(nil, tr("已找不到可核对的上传记录。"))
                    return
                }
                let key = domain.identifier.rawValue
                let login = try NativeProviderVault.read(domain: key)
                let credentials = DAVAccessCredentials(endpoint: login.endpoint, username: login.username,
                                                        password: login.password, connectionID: key)
                let index = NativeProviderIndex(account: key)
                let url = try index.url(for: target.item, endpoint: login.endpoint)
                let entry = try await DAVFiles.metadata(at: url, credentials: credentials, timeout: 18)
                var match = UploadCloudCheck.compare(entry, expectedBytes: target.expectedBytes, initial: target.confirmation)
                if match.result == .unavailable { match.failure = .incomplete }
                if !Task.isCancelled { reply(try JSONEncoder().encode(match), nil) }
            } catch {
                guard !Task.isCancelled else { return }
                let reason: UploadCloudCheck.Failure
                switch error as? DAVProbeError {
                case .http(401), .http(403): reason = .authorization
                case .network, .http(408), .http(425), .http(429), .http(500...599): reason = .transient
                default: reason = error is URLError ? .transient : .location
                }
                let failure = UploadCloudCheck(result: .unavailable, checkedAt: Date(), name: nil, failure: reason)
                reply(try? JSONEncoder().encode(failure), nil)
            }
        }
        NSXPCConnection.current()?.invalidationHandler = { work.cancel() }
    }

    func verifyAndReleaseUploadCopies(request: Data, reply: @escaping (Data?, String?) -> Void) {
        uploadCopies(request: request, release: true, reply: reply)
    }

    func uploadCopies(request: Data, release: Bool, reply: @escaping (Data?, String?) -> Void) {
        let work = Task {
            do {
                let ids = try JSONDecoder().decode([UUID].self, from: request)
                guard ids.count <= UploadCopyResult.limit else {
                    reply(nil, tr("请选择不超过 \(UploadCopyResult.limit) 个项目。"))
                    return
                }
                let results = try await ProviderUploadCopies.process(domain: domain, ids: ids, release: release)
                if !Task.isCancelled { reply(try JSONEncoder().encode(results), nil) }
            } catch {
                if !Task.isCancelled { reply(nil, error.localizedDescription) }
            }
        }
        NSXPCConnection.current()?.invalidationHandler = { work.cancel() }
    }
}

enum ProviderUploadCopies {
    static func process(domain: NSFileProviderDomain, ids: [UUID], release: Bool) async throws -> [UploadCopyResult] {
        guard let manager = NSFileProviderManager(for: domain) else { throw NSFileProviderError(.providerNotFound) }
        let root = try await manager.getUserVisibleURL(for: .rootContainer)
        let access = root.startAccessingSecurityScopedResource()
        defer { if access { root.stopAccessingSecurityScopedResource() } }
        let folder = root.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let index = NativeProviderIndex(account: domain.identifier.rawValue)
        let store = NativeRetentionStore(account: domain.identifier.rawValue)
        let targets = try ProviderActivity.shared.uploadTargets(domain, ids: ids)
        var results: [UploadCopyResult] = []
        for id in ids {
            try Task.checkCancellation()
            guard let target = targets[id] else {
                results.append(.init(id: id, state: .unavailable, message: tr("没有可确认的上传记录。")))
                continue
            }
            do {
                let url = try await manager.getUserVisibleURL(for: target.item)
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let components = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
                var state = stat()
                guard components.count > folder.count, components.starts(with: folder), lstat(url.path, &state) == 0,
                      state.st_mode & S_IFMT == S_IFREG else {
                    results.append(.init(id: id, state: .unavailable, message: tr("访达中没有可识别的本地文件。")))
                    continue
                }
                if state.st_flags & UInt32(SF_DATALESS) != 0 {
                    results.append(.init(id: id, state: .cloudOnly))
                    continue
                }
                let bytes = max(0, Int64(state.st_blocks)) * 512
                if try index.ancestors(of: target.item).contains(where: store.isPinned) {
                    results.append(.init(id: id, state: .retained, bytes: bytes, message: tr("文件或上级文件夹已长期保留。")))
                } else if state.st_nlink > 1 {
                    results.append(.init(id: id, state: .protected, bytes: bytes, message: tr("本机有共享链接，已保留副本。")))
                } else if release {
                    try await verifyAndRelease(domain: domain, manager: manager, target: target, index: index, store: store,
                                               url: url, original: state)
                    var after = stat()
                    let status = lstat(url.path, &after)
                    if status == 0, after.st_flags & UInt32(SF_DATALESS) != 0 {
                        results.append(.init(id: id, state: .released, bytes: bytes, message: tr("云端和本机 SHA-256 均与上传原件一致。")))
                    } else if status != 0, errno == ENOENT {
                        results.append(.init(id: id, state: .cloudOnly))
                    } else {
                        results.append(.init(id: id, state: .protected, bytes: bytes, message: tr("访达仍保留本机数据。请关闭预览后再试。")))
                    }
                } else {
                    results.append(.init(id: id, state: .available, bytes: bytes))
                }
            } catch is CancellationError { throw CancellationError() }
            catch UploadReleaseError.cloudMismatch {
                let check = UploadCloudCheck(result: .contentMismatch, checkedAt: Date(), name: target.confirmation?.name)
                results.append(.init(id: id, state: .protected, message: UploadReleaseError.cloudMismatch.localizedDescription, cloudCheck: check))
            }
            catch { results.append(.init(id: id, state: .protected, message: error.localizedDescription)) }
        }
        return results
    }

    private static func verifyAndRelease(domain: NSFileProviderDomain, manager: NSFileProviderManager,
                                         target: ProviderUploadTarget, index: NativeProviderIndex, store: NativeRetentionStore,
                                         url: URL, original: stat) async throws {
        let account = domain.identifier.rawValue
        let login = try NativeProviderVault.read(domain: account)
        let remote = try index.url(for: target.item, endpoint: login.endpoint)
        let credentials = DAVAccessCredentials(endpoint: login.endpoint, username: login.username, password: login.password, connectionID: account)
        let baseline = try index.uploadBaseline(for: target.item)
        let receipt = target.confirmation
        // Older transfers persisted the digest separately. Only accept a fingerprint
        // created during this exact upload, before its confirmed commit.
        let historical = baseline.flatMap { value in
            value.uploadedAt >= target.started && value.uploadedAt <= (receipt?.confirmedAt ?? .distantPast) ? value.fingerprint : nil
        }
        let proof = try UploadReleaseVerification(remote: remote, credentials: credentials, receipt: receipt,
                                                   fingerprint: receipt?.fingerprint ?? historical)
        func checkLocalState() throws {
            let chain = try index.ancestors(of: target.item)
            guard !chain.contains(where: store.isPinned),
                  !ProviderPendingWrites.shared.isBusy(domain: account, items: chain.map(\.rawValue)),
                  try index.url(for: target.item, endpoint: login.endpoint) == remote else { throw UploadReleaseError.pending }
            var current = stat()
            guard lstat(url.path, &current) == 0, isSameFile(current, original) else { throw UploadReleaseError.localMismatch }
        }
        try await requireSynced(manager, item: target.item, chain: index.ancestors(of: target.item), phase: .preflight)
        try checkLocalState()
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw UploadReleaseError.localMismatch }
        let local = try { () throws -> UploadFingerprint in
            let reader = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? reader.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, isSameFile(info, original) else { throw UploadReleaseError.localMismatch }
            return try ManagedUpload.fingerprint(reader)
        }()
        guard local == proof.fingerprint else { throw UploadReleaseError.localMismatch }
        try checkLocalState()
        try await proof.verifyCloud()
        try await requireSynced(manager, item: target.item, chain: index.ancestors(of: target.item), phase: .readBack(local, proof.fingerprint))
        _ = try await proof.currentVersion()
        let active = try NativeProviderVault.read(domain: account)
        guard active.endpoint == login.endpoint, active.username == login.username else { throw UploadReleaseError.versionChanged }
        try checkLocalState()
        try Task.checkCancellation()
        try await store.release(target.item, ancestors: index.ancestors(of:), evict: manager.evictItem(identifier:),
                                download: { try await manager.requestDownloadForItem(withIdentifier: $0) })
    }

    private static func isSameFile(_ current: stat, _ original: stat) -> Bool {
        current.st_dev == original.st_dev && current.st_ino == original.st_ino && current.st_size == original.st_size &&
        current.st_mode & S_IFMT == S_IFREG && current.st_nlink == 1 && current.st_flags & UInt32(SF_DATALESS) == 0 &&
        current.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec && current.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec &&
        current.st_ctimespec.tv_sec == original.st_ctimespec.tv_sec && current.st_ctimespec.tv_nsec == original.st_ctimespec.tv_nsec
    }

    // A materialized row may keep reporting isUploaded=false even after the
    // upload completed. A manual request may only use an independent confirmation
    // after matching the original upload, full local bytes and a fresh DAV GET.
    // Neither path skips pending changes, active writes, upload errors or pins.
    enum ReleasePhase {
        case preflight
        case readBack(UploadFingerprint, UploadFingerprint?)
        func allowsStatus(_ uploaded: Bool?) -> Bool {
            if uploaded != false { return true }
            switch self {
            case .preflight: return true  // permission to read, never to evict
            case .readBack(let local, let original):
                return local.sha256.count == 32 && local.bytes >= 0 && local == original
            }
        }
    }

    static func requireSynced(_ manager: NSFileProviderManager, item id: NSFileProviderItemIdentifier,
                                      chain: [NSFileProviderItemIdentifier], phase: ReleasePhase) async throws {
        // Content-policy and last-use updates propagate asynchronously. Only retry
        // metadata checks here. Never retry an eviction or a DAV mutation.
        for attempt in 0...2 {
            try Task.checkCancellation()
            let pending = manager.enumeratorForPendingItems()
            defer { pending.invalidate() }
            let writes = try await SystemSetPage.all(from: pending)
            guard !pending.isMaximumSizeReached else { throw blocked(tr("访达返回的待同步清单不完整。")) }
            if let write = writes.first(where: { chain.contains($0.itemIdentifier) }) {
                if attempt < 2 { try await Task.sleep(for: .milliseconds(650)); continue }
                throw blocked(write.itemIdentifier == id ? tr("文件仍在访达待同步队列中。") : tr("上级目录仍有待同步操作。"))
            }
            let materialized = manager.enumeratorForMaterializedItems()
            defer { materialized.invalidate() }
            let rows = try await SystemSetPage.all(from: materialized)
            if let item = rows.first(where: { $0.itemIdentifier == id }) {
                guard (item.uploadingError ?? nil) == nil else { throw blocked(tr("访达报告文件上传失败。")) }
                guard item.isUploading != true else { throw blocked(tr("访达仍在上传这个文件。")) }
                if rows.contains(where: { chain.contains($0.itemIdentifier) && $0.contentPolicy == .downloadEagerlyAndKeepDownloaded }) {
                    if attempt < 2 { try await Task.sleep(for: .milliseconds(650)); continue }
                    throw blocked(tr("访达尚未取消此文件或上级目录的保留策略。"))
                }
                guard phase.allowsStatus(item.isUploaded) else { throw blocked(tr("访达未确认完成，且缺少相符的原始上传指纹。")) }
                return
            }
            if attempt == 2 { throw blocked(tr("访达的本机下载清单尚未包含此文件。")) }
            try await Task.sleep(for: .milliseconds(650))
        }
        throw UploadReleaseError.pending
    }

    static func blocked(_ reason: String) -> NSError {
        NSError(domain: "MochiMount.ProtectedCopy", code: 1,
                userInfo: [NSLocalizedDescriptionKey: reason + tr("已保留本机副本，请稍后刷新。")])
    }

}

extension NativeProvider {
    func openVerificationWindow(_ ticket: UUID, purpose: String = "verify") async throws {
        try await openHostAction(FinderVerificationTarget.launchURL(ticket: ticket, purpose: purpose))
    }

    func openHostAction(_ link: URL) async throws {
        var host = Bundle.main.bundleURL
        while host.pathComponents.count > 1 {
            host.deleteLastPathComponent()
            if host.pathExtension == "app", Bundle(url: host)?.bundleIdentifier == "app.kcloudplus.desktop" {
                _ = try await NSWorkspace.shared.open([link], withApplicationAt: host, configuration: .init())
                return
            }
        }
        throw CocoaError(.executableNotLoadable)
    }
}
