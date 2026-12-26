import AppKit
import FileProvider
import Foundation

/// These identifiers come from an authenticated extension snapshot for this account.
/// Host requests carry only a transfer UUID.
struct NativeIssueRecord: Decodable {
    let id: UUID
    let state: String
    let direction: String?
    let itemID: String?
    let parentID: String?
    let conflictItemID: String?
    let issueKind: String?
    let retryKind: String?
    let resolvedBy: UUID?

    var isIssue: Bool { state == "failed" || issueKind != nil }

    func targets(conflict: Bool) -> [(id: NSFileProviderItemIdentifier, folder: Bool)] {
        if conflict {
            guard issueKind == "conflictCopy", let conflictItemID else { return [] }
            return [(.init(conflictItemID), false)]
        }
        var result: [(NSFileProviderItemIdentifier, Bool)] = []
        if let itemID { result.append((.init(itemID), false)) }
        if let parentID, parentID != itemID { result.append((.init(parentID), true)) }
        return result
    }

    func retryTarget(in rows: [Self]) throws -> (id: NSFileProviderItemIdentifier, uploading: Bool) {
        guard state == "failed", resolvedBy == nil, conflictItemID == nil,
              let itemID, let retryKind, retryKind == direction, ["upload", "download"].contains(retryKind),
              let index = rows.firstIndex(where: { $0.id == id }),
              !rows[..<index].contains(where: { $0.itemID == itemID && $0.direction == direction }),
              ![NSFileProviderItemIdentifier.rootContainer, .workingSet, .trashContainer].contains(.init(itemID)) else {
            throw CloudFailure(tr("此记录已更新或无法安全重试，请在访达查看当前项目。"))
        }
        return (.init(itemID), retryKind == "upload")
    }
}

extension DomainManager {
    static func actOnIssue(account: String, id: UUID, retry: Bool, conflict: Bool) async throws {
        guard let domain = try await domain(account), domain.userEnabled, !domain.isDisconnected,
              let manager = NSFileProviderManager(for: domain) else { throw CloudFailure(tr("此账号的访达位置当前不可用。")) }
        guard let snapshot = try await activity(account: account),
              let rows = try? JSONDecoder().decode([NativeIssueRecord].self, from: snapshot),
              let row = rows.first(where: { $0.id == id }), row.isIssue else {
            throw CloudFailure(tr("访达已无法验证这条同步记录，请刷新问题中心。"))
        }
        if retry {
            let target = try row.retryTarget(in: rows)
            if target.uploading {
                // A new modification on a clean file would push old content after an unrelated change.
                // Ask only for contents that File Provider still lists as a failed pending upload.
                guard try await pendingUpload(account: account, target: target.id),
                      try await hasVisibleFile(target.id, manager: manager) else {
                    throw CloudFailure(tr("系统当前未报告此文件有失败的待上传更改，请在访达核对同步状态。"))
                }
                try await manager.requestModification(of: .contents, forItemWithIdentifier: target.id, options: [])
            } else { try await manager.requestDownloadForItem(withIdentifier: target.id) }
            return
        }
        for target in row.targets(conflict: conflict) {
            guard let url = try? await manager.getUserVisibleURL(for: target.id) else { continue }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            var info = stat()
            guard lstat(url.path, &info) == 0 else { continue }
            if target.folder, let finder = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder") {
                _ = try await NSWorkspace.shared.open([url], withApplicationAt: finder, configuration: .init())
            } else { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            return
        }
        throw CloudFailure(conflict ? tr("访达尚未找到此冲突副本，请刷新所在文件夹后重试。") : tr("项目及原文件夹均无法在访达定位，可能已被移走。"))
    }

    private static func hasVisibleFile(_ id: NSFileProviderItemIdentifier, manager: NSFileProviderManager) async throws -> Bool {
        let root = try await manager.getUserVisibleURL(for: .rootContainer)
        let file = try await manager.getUserVisibleURL(for: id)
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        let base = root.standardizedFileURL.pathComponents, parts = file.standardizedFileURL.pathComponents
        var info = stat()
        return parts.count > base.count && parts.starts(with: base) && lstat(file.path, &info) == 0 &&
            info.st_mode & S_IFMT == S_IFREG && info.st_flags & UInt32(SF_DATALESS) == 0
    }

    // The credential broker can resolve the domain even on systems that
    // reject enumerating the pending set from outside the actual provider.
    // Ask the same extension that owns the queue, using the restricted XPC service.
    static func pendingSetEmpty(account: String) async throws -> Bool {
        try await !pendingUpload(account: account, target: nil)
    }

    private static func pendingUpload(account: String, target: NSFileProviderItemIdentifier?) async throws -> Bool {
        try await providerResponse(account: account, timeout: 15) { proxy, reply in
            proxy.pendingChanges(failedUpload: target?.rawValue, reply: reply)
        }
    }
}
