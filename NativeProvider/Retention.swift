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
                if ["verifyCloudFile", "watchFolder", "scanFolder"].contains(action) {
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
