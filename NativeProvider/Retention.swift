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
        let index = NativeProviderIndex(account: account)
        switch action {
        case "keep", "unkeep":
            let ancestors = try index.ancestors(of: id)
            let entry = try? index.cachedEntry(for: id)?.entry
            try store.set(id, pinned: action == "keep", name: entry?.name, isDirectory: entry?.isDirectory)
            await ProviderOfflineReadiness.shared.invalidate(domain)
            if ancestors.count > 1 { try await manager.signalEnumerator(for: ancestors[1]) }
            try await manager.signalEnumerator(for: .workingSet)
            if action == "keep" { try await manager.requestDownloadForItem(withIdentifier: id) }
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
        await store.prune(before: FinderCacheRetention.cutoff(at: now, maxAgeHours: maxAgeHours),
                          ancestors: index.ancestors(of:), visibleURL: manager.getUserVisibleURL(for:),
                          evict: manager.evictItem(identifier:), download: { try await manager.requestDownloadForItem(withIdentifier: $0) })
    }
}

extension ProviderService {
    func cacheDiskUsage(reply: @escaping (Data?, String?) -> Void) {
        let connection = NSXPCConnection.current()
        let work = Task {
            do {
                let usage = try await ProviderCacheDisk.scan(domain: domain)
                if !Task.isCancelled { reply(try JSONEncoder().encode(usage), nil) }
            } catch { if !Task.isCancelled { reply(nil, error.localizedDescription) } }
        }
        connection?.invalidationHandler = { work.cancel() }
    }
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
        maintainRetention(maxAgeHours: maxAgeHours, reserveGiB: 0, reply: reply)
    }
    func maintainRetention(maxAgeHours: Int, reserveGiB: Int, reply: @escaping (String?) -> Void) {
        let connection = NSXPCConnection.current()
        let work = Task {
            await NativeRetention.prune(domain: domain, maxAgeHours: maxAgeHours)
            do {
                if !Task.isCancelled, CacheDiskPressure.validated(reserveGiB) > 0,
                   let manager = NSFileProviderManager(for: domain),
                   let root = try? await manager.getUserVisibleURL(for: .rootContainer) {
                    let scope = root.startAccessingSecurityScopedResource()
                    defer { if scope { root.stopAccessingSecurityScopedResource() } }
                    if let free = CacheDiskPressure.available(at: root), free < CacheDiskPressure.bytes(reserveGiB) {
                        _ = try await ProviderCacheDisk.scan(domain: domain, reserveGiB: reserveGiB)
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
                if action == "verifyCloudFile" {
                    guard itemIdentifiers.count == 1, let id = itemIdentifiers.first else { throw CocoaError(.featureUnsupported) }
                    let ticket = try index.issueVerification(for: id)
                    try Task.checkCancellation()
                    try await openVerificationWindow(ticket)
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
