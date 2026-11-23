import CryptoKit
import Darwin
import FileProvider
import Foundation

enum NativeRetention {
    static func apply(_ action: String, id: NSFileProviderItemIdentifier, domain: NSFileProviderDomain) async throws {
        guard id != .rootContainer, id != .workingSet, id != .trashContainer, let manager = NSFileProviderManager(for: domain) else {
            throw CocoaError(.featureUnsupported)
        }
        let account = domain.identifier.rawValue
        let store = NativeRetentionStore(account: account)
        let ancestors = try NativeProviderIndex(account: account).ancestors(of: id)
        switch action {
        case "keep", "unkeep":
            try store.set(id, pinned: action == "keep")
            if ancestors.count > 1 { try await manager.signalEnumerator(for: ancestors[1]) }
            try await manager.signalEnumerator(for: .workingSet)
            if action == "keep" { try await manager.requestDownloadForItem(withIdentifier: id) }
        case "release":
            guard !ancestors.contains(where: store.isPinned) else {
                throw NSError(domain: "KCloudRetention", code: 1, userInfo: [NSLocalizedDescriptionKey: "请先取消此项目或上级文件夹的长期保留。"])
            }
            try await manager.evictItem(identifier: id)
        default: throw CocoaError(.featureUnsupported)
        }
    }

    static func prune(domain: NSFileProviderDomain, maxAgeHours: Int, now: Date = Date()) async {
        guard let manager = NSFileProviderManager(for: domain) else { return }
        let account = domain.identifier.rawValue
        let store = NativeRetentionStore(account: account)
        let index = NativeProviderIndex(account: account)
        await store.prune(before: FinderCacheRetention.cutoff(at: now, maxAgeHours: maxAgeHours),
                          ancestors: index.ancestors(of:), visibleURL: manager.getUserVisibleURL(for:),
                          evict: manager.evictItem(identifier:), download: { try await manager.requestDownloadForItem(withIdentifier: $0) })
    }
}

extension ProviderService {
    func retentionAction(identifier: String, action: String, reply: @escaping (String?) -> Void) {
        Task {
            do { try await NativeRetention.apply(action, id: .init(identifier), domain: domain); reply(nil) }
            catch { reply(error.localizedDescription) }
        }
    }
    func maintainRetention(reply: @escaping (String?) -> Void) {
        maintainRetention(maxAgeHours: FinderCacheRetention.defaultHours, reply: reply)
    }
    func maintainRetention(maxAgeHours: Int, reply: @escaping (String?) -> Void) {
        let connection = NSXPCConnection.current()
        let work = Task {
            await NativeRetention.prune(domain: domain, maxAgeHours: maxAgeHours)
            if !Task.isCancelled { reply(nil) }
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
