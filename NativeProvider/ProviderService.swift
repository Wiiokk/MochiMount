import Foundation
import FileProvider
import OSLog

final class ProviderService: NSObject, NSFileProviderServiceSource, NSXPCListenerDelegate, NativeProviderBootstrap {
    let domain: NSFileProviderDomain
    private let directoryReconciliation: DirectoryReconciliation
    private let listener = NSXPCListener.anonymous()
    // FileProvider exposes this management channel only to processes authorized to manage this domain.
    let isRestricted = true
    let serviceName = ProviderBridge.service

    init(_ domain: NSFileProviderDomain) {
        self.domain = domain
        directoryReconciliation = DirectoryReconciliation(domain)
        super.init()
        listener.delegate = self
        listener.resume()
    }
    func makeListenerEndpoint() throws -> NSXPCListenerEndpoint { listener.endpoint }
    func runtimeBuild(reply: @escaping (Data?, String?) -> Void) {
        guard let current = MochiBuild(info: Bundle.main.infoDictionary, url: Bundle.main.bundleURL),
              let data = try? JSONEncoder().encode(current) else {
            reply(nil, tr("无法读取当前访达扩展版本。"))
            return
        }
        reply(data, nil)
    }
    func invalidate() { directoryReconciliation.invalidate(); listener.invalidate() }
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == geteuid() else { return false }
        connection.exportedInterface = NSXPCInterface(with: NativeProviderBootstrap.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }
    func checkConfiguration(reply: @escaping (String?) -> Void) {
        do {
            _ = try NativeProviderVault.read(domain: domain.identifier.rawValue)
            reply(nil)
            directoryReconciliation.schedule()
        }
        catch { reply(error.localizedDescription) }
    }
    func configure(endpoint: String, username: String, password: String, readOnly: Bool, reply: @escaping (String?) -> Void) {
        do {
            guard let url = URL(string:endpoint), !username.isEmpty, !password.isEmpty else { throw DAVProbeError.invalidCredentials }
            try DAVProbe.validateEndpoint(url)
            try NativeProviderVault.write(.init(endpoint:url, username:username, password:password, readOnly:readOnly),
                                          domain:domain.identifier.rawValue)
            directoryReconciliation.reset()
            reply(nil)
            directoryReconciliation.schedule()
        } catch { reply(tr("无法保存访达位置的钥匙串凭据。\((error as NSError).code)")) }
    }
    func pendingChanges(failedUpload: String?, reply: @escaping (Data?, String?) -> Void) {
        let task = Task.detached(priority: .utility) { [domain] in
            let log = Logger(subsystem: "app.kcloudplus.desktop", category: "PendingChanges")
            do {
                guard let manager = NSFileProviderManager(for: domain) else { throw NSFileProviderError(.providerNotFound) }
                let target = failedUpload.map { NSFileProviderItemIdentifier($0) }
                let pending = try await SystemSetPage.pendingUpload(target, enumerator: manager.enumeratorForPendingItems())
                if target == nil { log.notice("Pending changes present: \(pending, privacy: .public)") }
                reply(try JSONEncoder().encode(pending), nil)
            } catch {
                log.error("Pending enumeration failed with code \((error as NSError).code, privacy: .public)")
                reply(nil, tr("无法核实访达待同步项目（\((error as NSError).code)）。"))
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 12) { task.cancel() }
    }

    func reviewPriorChanges(request: Data, reply: @escaping (Data?, String?) -> Void) {
        let task = Task.detached(priority: .utility) { [domain] in
            let log = Logger(subsystem: "app.kcloudplus.desktop", category: "PendingChanges")
            do {
                guard request.count <= 32_768, let manager = NSFileProviderManager(for: domain) else {
                    throw NSFileProviderError(.providerNotFound)
                }
                let requested = try JSONDecoder().decode([UUID].self, from: request)
                guard requested.count <= 600 else { throw NSFileProviderError(.noSuchItem) }
                let ids = Set(requested)
                let rows = try await SystemSetPage.completePendingItems(manager.enumeratorForPendingItems())
                let set = PendingMembership(rows)
                // A queue-only check must not load or recover the transfer journal.
                let index = NativeProviderIndex(account: domain.identifier.rawValue)
                let inactive = ids.isEmpty ? Set<UUID>() : try ProviderActivity.shared.inactiveNotes(domain, ids: ids) { item, parent, name in
                    // Legacy failed MKCOL records may not have acquired a Finder ID.
                    // Only an existing, indexed directory can be checked this way.
                    let id: NSFileProviderItemIdentifier
                    if let item { id = .init(item) }
                    else {
                        guard let child = try index.offlineIDs(root: .init(parent), relative: [name])[name],
                              try index.cachedEntry(for: child)?.entry.isDirectory == true else { return false }
                        id = child
                    }
                    return set.excludes(item: id.rawValue, parent: parent, name: name)
                }
                try Task.checkCancellation()
                let stamp = set.membershipStamp
                try Task.checkCancellation()
                let repair = self.directoryReconciliation.review(rows)
                let result = PendingReview(inactive: inactive, pending: set.count, uploading: set.uploading,
                                           uploadErrors: set.errors, checkedAt: Date(),
                                           repair: repair, membershipStamp: stamp)
                log.notice("System pending \(set.count, privacy: .public), uploading \(set.uploading, privacy: .public), errors \(set.errors, privacy: .public), historical \(inactive.count, privacy: .public)")
                reply(try JSONEncoder().encode(result), nil)
            } catch {
                log.error("Pending review failed with code \((error as NSError).code, privacy: .public)")
                reply(nil, tr("访达未能完成历史核对，保留所有待处理记录。"))
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 12) { task.cancel() }
    }

    func revoke(reply: @escaping (String?) -> Void) {
        let account = domain.identifier.rawValue
        let busy = tr("访达正在处理文件，请等任务完成后再试。")
        guard ProviderPendingWrites.shared.beginRevoke(account) else { reply(busy); return }
        defer { ProviderPendingWrites.shared.endRevoke(account) }
        guard !ProviderActivity.shared.hasRunningWork(domain) else { reply(busy); return }
        do {
            try NativeProviderVault.remove(domain: account)
            directoryReconciliation.reset()
            Task { await ProviderOfflineReadiness.shared.invalidate(domain); reply(nil) }
        }
        catch { reply(tr("无法撤销访达位置的钥匙串授权。\((error as NSError).code)")) }
    }

    func cancelDownload(identifier: String, reply: @escaping (String?) -> Void) {
        guard let id = UUID(uuidString: identifier), ProviderActivity.shared.cancelDownload(domain, id: id) else {
            reply(tr("这次下载已结束，或已不在运行中。"))
            return
        }
        reply(nil)
    }
}
