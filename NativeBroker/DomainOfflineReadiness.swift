import AppKit
import FileProvider

extension DomainManager {
    static func offlineReadiness(account: String, refresh: Bool) async throws -> FinderOfflineSnapshot {
        try await providerResponse(account: account) { proxy, reply in proxy.offlineReadiness(refresh: refresh, reply: reply) }
    }

    static func offlineTarget(account: String, folder: String, item: String, retry: Bool) async throws {
        guard let domain = try await domain(account), domain.userEnabled, !domain.isDisconnected,
              let manager = NSFileProviderManager(for: domain) else { throw CloudFailure(tr("当前账号的访达位置不可用。")) }
        // The extension owns the index and pin record. Validate ancestry again on every action.
        try await message(domain) { proxy, done in
            proxy.offlineTarget(folder: folder, item: item, retry: retry, reply: done)
        }
        if !retry {
            let url = try await manager.getUserVisibleURL(for: .init(item))
            let scope = url.startAccessingSecurityScopedResource()
            defer { if scope { url.stopAccessingSecurityScopedResource() } }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }
}
