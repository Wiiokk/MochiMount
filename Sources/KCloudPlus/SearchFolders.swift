import Foundation
import AppKit
import SwiftUI

/// One explicit, cancellable scan at a time. No content requests, file uploads
/// or stored credentials. A partial tree is never evidence of a deletion.
@MainActor final class SearchFolders: ObservableObject {
    static let shared = SearchFolders()
    @Published private(set) var account: String?
    @Published private(set) var progress = ""
    @Published private(set) var worker: Task<Void, Never>?
    @Published private(set) var revision = 0

    func select(_ cloud: CloudModel) {
        guard worker == nil, let root = cloud.mountedPath, let key = cloud.savedConnectionID else { return }
        let picker = NSOpenPanel()
        picker.title = tr("选择要索引的目录")
        picker.message = tr("请选择当前 123云盘 内的文件夹。只读取文件名、修改时间、大小和版本信息。")
        picker.prompt = tr("选择目录")
        picker.directoryURL = URL(fileURLWithPath: root)
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.canCreateDirectories = false
        picker.allowsMultipleSelection = false
        guard picker.runModal() == .OK, let selected = picker.url, cloud.savedConnectionID == key else { return }
        let base = URL(fileURLWithPath: root).standardizedFileURL.pathComponents
        let components = selected.standardizedFileURL.pathComponents
        guard components.starts(with: base) else {
            account = key
            progress = tr("请选择 123云盘 位置内的目录。")
            return
        }
        start(Array(components.dropFirst(base.count)), in: cloud)
    }

    func stop(_ key: String) {
        guard account == key else { return }
        worker?.cancel()
    }

    func start(_ root: [String], in cloud: CloudModel) {
        guard worker == nil, let key = cloud.savedConnectionID else { return }
        let hit = IndexHit(parts: root, directory: true, size: nil, modified: nil)
        account = key
        guard root.isEmpty || hit.visible else { progress = tr("无法索引该位置。"); return }
        let confirm = NSAlert()
        confirm.messageText = tr("递归索引「\(root.last ?? tr("123云盘"))」？")
        confirm.informativeText = tr("分批读取目录元数据，不下载文件。仅在应用运行期间进行，关闭搜索窗口后可以继续。每次至多 25,000 项，低流量和低电量模式下会等待。")
        confirm.addButton(withTitle: tr("取消"))
        confirm.addButton(withTitle: tr("开始索引"))
        guard confirm.runModal() == .alertSecondButtonReturn, cloud.savedConnectionID == key, worker == nil else { return }
        progress = tr("正在准备…")
        worker = Task {
            defer { worker = nil }
            do {
                let c = try cloud.accessCredentials()
                guard c.connectionID == key else { throw FileCacheError.remoteChanged }
                let url = try root.reduce(c.endpoint) { try DAVFiles.safeChildURL(endpoint: c.endpoint, directory: $0, name: $1) }
                var queue = [url]
                var cursor = 0
                var items: [IndexHit] = []
                var seen = Set<String>()
                var limited = false
                var errors = 0
                if !root.isEmpty { items.append(hit) }
                scan: while cursor < queue.count {
                    try Task.checkCancellation()
                    guard let same = cloud.savedProfile, same.credentialID == key, same.endpoint == c.endpoint else {
                        throw FileCacheError.remoteChanged
                    }
                    if NetworkPolicy.shared.deferBackground {
                        progress = tr("等待网络或传输策略允许 · \(items.count) 项")
                        try await Task.sleep(for: .seconds(2))
                        continue
                    }
                    let folder = queue[cursor]
                    cursor += 1
                    progress = tr("已读取 \(cursor - 1) 个目录 · \(items.count) 项")
                    do {
                        let live = try cloud.accessCredentials()
                        guard live.connectionID == key && live.endpoint == c.endpoint else { throw FileCacheError.remoteChanged }
                        let listing = try await DAVFiles.list(endpoint: c.endpoint, username: live.username, password: live.password,
                                                              directory: folder, timeout: 30, requireComplete: true)
                        let relative = Array(folder.pathComponents.dropFirst(c.endpoint.pathComponents.count))
                        for entry in listing {
                            try Task.checkCancellation()
                            let path = try BrowserSafety.relative(entry.url, endpoint: c.endpoint)
                            guard path.dropLast().elementsEqual(relative) else { throw DAVFileError.invalidPath }
                            let row = IndexHit(parts: path, directory: entry.isDirectory, size: entry.size,
                                               modified: entry.modifiedAt, etag: entry.etag)
                            guard row.visible, seen.insert(row.id).inserted else { continue }
                            guard items.count < 25_000 else { limited = true; break scan }
                            items.append(row)
                            if entry.isDirectory { queue.append(entry.url) }
                        }
                    } catch {
                        try Task.checkCancellation()
                        if cursor == 1 || ReconnectReason.recognizes(error) || ConnectionRecoveryPolicy.isTransient(error) { throw error }
                        errors += 1
                        if errors >= 5 { limited = true; break }
                    }
                    try await Task.sleep(for: .milliseconds(220))
                }
                try Task.checkCancellation()
                guard key == cloud.savedConnectionID else { throw FileCacheError.remoteChanged }
                let partial = limited || errors > 0
                let result = await SearchIndex.shared.merge(items, account: key, truncated: partial, scope: .tree(root))
                guard !Task.isCancelled else { return }
                progress = tr("已扫描 \(cursor) 个目录 · \(items.count) 项") +
                    (errors > 0 ? tr(" · \(errors) 个目录未读完") : "") + (result.partial ? tr(" · 仅部分索引") : "")
                revision += 1
            } catch is CancellationError { progress = tr("本轮索引已停止。") }
            catch { progress = tr("索引未完成。\(error.localizedDescription)") }
        }
    }
}
