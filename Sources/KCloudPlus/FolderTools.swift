import AppKit
import Combine
import Foundation
import UserNotifications

struct CloudFolderScan {
    var fileCount = 0
    var directoryCount = 0
    var bytes: Int64 = 0
    var exceedsRange = false
    var unknownSizes = 0
    struct Failure {
        let group: URL
        let reason: String
    }
    var denied: [URL: Failure] = [:]
    var unknownGroups: Set<URL> = []
    var unreadable: Int { denied.count }
    var incomplete: Bool { exceedsRange || unreadable > 0 || unknownSizes > 0 }
    func isIncomplete(_ group: URL) -> Bool {
        unknownGroups.contains(group) || denied.values.contains { $0.group == group }
    }
    var largest: [DAVEntry] = []
    var subfolders: [URL: Int64] = [:]

    static func walk(_ root: URL, retrying previous: Self? = nil, list: (URL) async throws -> [DAVEntry],
                     report: @MainActor (Self) -> Void) async throws -> Self {
        // A failed directory contributed no children. Retrying exactly that subtree
        // preserves already counted siblings, including any unknown file sizes.
        var result = previous ?? Self()
        var queue: [(URL, URL?)] = previous.map { $0.denied.map { ($0.key, $0.value.group) } } ?? [(root, nil)]
        var visited: Set<URL> = [root.standardized]
        var cursor = 0
        while cursor < queue.count {
            try Task.checkCancellation()
            let (folder, parentGroup) = queue[cursor]
            cursor += 1
            let entries: [DAVEntry]
            do { entries = try await list(folder) }
            catch {
                try Task.checkCancellation()
                guard let parentGroup else { throw error }
                result.denied[folder] = Failure(group: parentGroup, reason: error.localizedDescription)
                await report(result)
                continue
            }
            result.denied[folder] = nil
            for entry in entries {
                try Task.checkCancellation()
                guard visited.insert(entry.url.standardized).inserted else { continue }
                if entry.isDirectory {
                    let group = parentGroup ?? entry.url
                    if result.subfolders[group] == nil { result.subfolders[group] = 0 }
                    result.directoryCount += 1
                    queue.append((entry.url, group))
                } else {
                    result.fileCount += 1
                    guard let size = entry.size, size >= 0 else {
                        result.unknownSizes += 1
                        if let group = parentGroup { result.unknownGroups.insert(group) }
                        continue
                    }
                    let total = result.bytes.addingReportingOverflow(size)
                    result.exceedsRange = result.exceedsRange || total.overflow
                    result.bytes = total.overflow ? .max : total.partialValue
                    if let group = parentGroup {
                        let subtotal = result.subfolders[group, default: 0].addingReportingOverflow(size)
                        if subtotal.overflow { result.unknownGroups.insert(group) }
                        result.subfolders[group] = subtotal.overflow ? .max : subtotal.partialValue
                    }
                    if result.largest.count < 12 || size >= result.largest.last?.size ?? 0 {
                        result.largest.append(entry)
                        result.largest.sort { ($0.size ?? 0, $0.name) > ($1.size ?? 0, $1.name) }
                        if result.largest.count > 12 { result.largest.removeLast() }
                    }
                }
            }
            await report(result)
        }
        return result
    }
}

struct CloudFolderWatch: Codable, Identifiable {
    struct Stamp: Equatable, Codable {
        let folder: Bool
        let size: Int64?
        let modified: Date?
        let etag: String?

        func sameMetadata(as other: Self) -> Bool {
            func tag(_ raw: String) -> String { raw.hasPrefix("W/") ? String(raw.dropFirst(2)) : raw }
            if folder != other.folder { return false }
            if let size, let candidate = other.size, size != candidate { return false }
            if let modified, let candidate = other.modified, modified != candidate { return false }
            if let etag, let candidate = other.etag, tag(etag) != tag(candidate) { return false }
            return true
        }
    }
    struct Change: Codable, Identifiable {
        let id: UUID
        let url: URL
        let kind: String
        let date: Date
    }
    let id: UUID
    let url: URL
    var snapshot: [URL: Stamp]?
    var checked: Date?
    var error: String?
    var changes: [Change] = []
    var notificationKinds: Set<String>?
    static let kinds = [tr("新增"), tr("修改"), tr("移出")]

    @discardableResult
    mutating func accept(_ entries: [DAVEntry], at now: Date) -> [String: Int] {
        var next: [URL: Stamp] = [:]
        var notifications: [String: Int] = [:]
        for entry in entries {
            next[entry.url] = Stamp(folder: entry.isDirectory, size: entry.size, modified: entry.modifiedAt, etag: entry.etag)
        }
        if let old = snapshot {
            var additions: [Change] = []
            for (url, stamp) in next where old[url]?.sameMetadata(as: stamp) != true {
                additions.append(.init(id: UUID(), url: url, kind: old[url] == nil ? tr("新增") : tr("修改"), date: now))
            }
            for url in old.keys where next[url] == nil {
                additions.append(.init(id: UUID(), url: url, kind: tr("移出"), date: now))
            }
            changes = Array((additions.sorted { $0.url.path < $1.url.path } + changes).prefix(100))
            for addition in additions where notificationKinds?.contains(addition.kind) == true {
                notifications[addition.kind, default: 0] += 1
            }
        }
        snapshot = next
        checked = now
        error = nil
        return notifications
    }
}

@MainActor
final class FolderTools: ObservableObject {
    let cloud: CloudModel
    @Published var mode = 0
    @Published private(set) var scan = CloudFolderScan()
    @Published private(set) var scanning = false
    @Published private(set) var scanURL: URL?
    @Published private(set) var watchMessage = ""
    @Published private(set) var scanMessage = ""
    @Published private(set) var scanFinished = false
    var message: String { mode == 0 ? watchMessage : scanMessage }
    @Published private(set) var polling = false
    @Published private var records: [String: [CloudFolderWatch]] = [:]
    var watches: [CloudFolderWatch] { cloud.savedConnectionID.flatMap { records[$0] } ?? [] }
    var changes: [CloudFolderWatch.Change] { watches.flatMap(\.changes).sorted { $0.date > $1.date } }
    private let store: URL
    private var scanTask: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var generation = UUID()
    private var observedAccount: String?
    private var binding: AnyCancellable?
    init(_ cloud: CloudModel) {
        self.cloud = cloud
        store = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("KCloud+/folder-watches.json")
        if let data = try? Data(contentsOf: store),
           let decoded = try? JSONDecoder().decode([String: [CloudFolderWatch]].self, from: data) { records = decoded }
        observedAccount = cloud.savedConnectionID
        binding = cloud.objectWillChange.debounce(for: .milliseconds(40), scheduler: RunLoop.main).sink { [weak self] in
            guard let self, observedAccount != cloud.savedConnectionID else { return }
            observedAccount = cloud.savedConnectionID
            generation = UUID(); scanTask?.cancel(); scanURL = nil; scanning = false
            scan = CloudFolderScan(); watchMessage = ""; scanMessage = ""; scanFinished = false
        }
    }

    func start() {
        guard timer == nil else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                if !NetworkPolicy.shared.deferBackground { await self?.refresh(background: true) }
                do { try await Task.sleep(for: .seconds(300)) } catch { return }
            }
        }
    }
    func stop() { timer?.cancel(); timer = nil; cancelScan() }
    func cancelScan() { scanTask?.cancel() }
    func showError(_ error: Error) {
        if mode == 0 { watchMessage = error.localizedDescription }
        else { scanMessage = error.localizedDescription }
    }
    func addWatch(_ url: URL) async throws {
        let c = try cloud.accessCredentials()
        try DAVFiles.validateTarget(url, under: c.endpoint)
        mode = 0
        if !watches.contains(where: { $0.url == url }) {
            records[c.connectionID, default: []].append(.init(id: UUID(), url: url))
            save()
        }
        await refresh()
    }
    func chooseWatchFolder() {
        guard cloud.nativeFinderEnabled, let path = cloud.mountedPath, let account = cloud.savedConnectionID else {
            watchMessage = tr("请先启用访达位置。")
            return
        }
        let panel = NSOpenPanel()
        panel.title = tr("关注云端子目录")
        panel.prompt = tr("关注")
        panel.message = tr("单独关注这个目录中的直接子项，不会递归扫描其他目录。")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        let root = URL(fileURLWithPath: path, isDirectory: true)
        panel.directoryURL = root
        guard panel.runModal() == .OK, let url = panel.url, account == cloud.savedConnectionID else { return }
        Task {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let state = try await NativeProviderHost.state(account: account)
                guard account == cloud.savedConnectionID, state.enabled,
                      state.root?.standardizedFileURL.path == path else { throw DAVFileError.stale }
                let parts = try DropDestinations.components(of: url, in: root)
                guard !parts.isEmpty, !BrowserSafety.possibleVault(parts) else {
                    throw CloudFailure(tr("请选择云盘内的普通子目录。"))
                }
                let endpoint = try cloud.accessCredentials().endpoint
                let remote = try parts.reduce(endpoint) { try DAVFiles.safeChildURL(endpoint: endpoint, directory: $0, name: $1) }
                try await addWatch(remote)
            } catch { showError(error) }
        }
    }

    func configureAlert(_ kind: String, enabled: Bool, id: UUID) {
        guard let account = cloud.savedConnectionID, let i = watches.firstIndex(where: { $0.id == id }),
              CloudFolderWatch.kinds.contains(kind) else { return }
        var kinds = watches[i].notificationKinds ?? []
        if enabled { kinds.insert(kind) } else { kinds.remove(kind) }
        records[account]?[i].notificationKinds = kinds
        save()
        guard enabled, Bundle.main.bundleURL.pathExtension == "app" else { return }
        Task {
            let center = UNUserNotificationCenter.current()
            let allowed = try? await center.requestAuthorization(options: [.alert])
            if account == cloud.savedConnectionID, allowed != true {
                watchMessage = tr("请在系统设置中允许 MochiMount 发送通知。")
            }
        }
    }
    func removeWatch(_ id: UUID) {
        guard let account = cloud.savedConnectionID else { return }
        records[account]?.removeAll { $0.id == id }
        save()
    }
    private func save() {
        do {
            try FileManager.default.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(records).write(to: store, options: .atomic)
        } catch { watchMessage = error.localizedDescription }
    }
    func refresh(background: Bool = false) async {
        guard !polling, !watches.isEmpty else { return }
        watchMessage = ""
        polling = true
        defer { polling = false }
        do {
            let c = try cloud.accessCredentials()
            var counts: [String: Int] = [:]
            for watch in watches {
                guard !Task.isCancelled, c.connectionID == cloud.savedConnectionID else { return }
                if background && NetworkPolicy.shared.deferBackground { break }
                let result: [DAVEntry]
                do {
                    result = try await DAVFiles.list(endpoint: c.endpoint, username: c.username, password: c.password,
                                                     directory: watch.url, timeout: 25, requireComplete: true)
                } catch {
                    guard !Task.isCancelled, c.connectionID == cloud.savedConnectionID else { return }
                    if let i = watches.firstIndex(where: { $0.id == watch.id }) { records[c.connectionID]?[i].error = error.localizedDescription }
                    continue
                }
                guard !Task.isCancelled, c.connectionID == cloud.savedConnectionID else { return }
                if let i = watches.firstIndex(where: { $0.id == watch.id }),
                   let changes = records[c.connectionID]?[i].accept(result, at: Date()) {
                    counts.merge(changes, uniquingKeysWith: +)
                }
            }
            save()
            if !counts.isEmpty && Bundle.main.bundleURL.pathExtension == "app" {
                let note = UNMutableNotificationContent()
                note.title = tr("关注的云端目录有变化")
                note.body = CloudFolderWatch.kinds.compactMap { kind in counts[kind].map { tr("\(kind) \($0) 项") } }.joined(separator: tr(" · "))
                // No folder names or paths on the lock screen.
                let request = UNNotificationRequest(identifier: "MochiMount.folder.changes", content: note, trigger: nil)
                try await UNUserNotificationCenter.current().add(request)
            }
        } catch { watchMessage = error.localizedDescription }
    }
    func count(_ url: URL, retryOnly: Bool = false) {
        let base = retryOnly && scanURL == url && scanFinished ? scan : nil
        mode = 1
        let token = UUID(); generation = token
        scanTask?.cancel()
        scanURL = url; scan = base ?? CloudFolderScan(); scanning = true; scanFinished = false; scanMessage = ""
        scanTask = Task {
            defer { if token == generation { scanning = false } }
            do {
                let c = try cloud.accessCredentials()
                try DAVFiles.validateTarget(url, under: c.endpoint)
                var lastUpdate = Date.distantPast
                let final = try await CloudFolderScan.walk(url, retrying: base) { folder in
                    try await DAVFiles.list(endpoint: c.endpoint, username: c.username, password: c.password,
                                            directory: folder, timeout: 30, requireComplete: true)
                } report: { partial in
                    if token == generation && Date().timeIntervalSince(lastUpdate) > 0.2 { self.scan = partial; lastUpdate = Date() }
                }
                guard c.connectionID == cloud.savedConnectionID, generation == token else { return }
                scan = final
                scanFinished = true
                scanMessage = final.exceedsRange ? tr("部分统计 · 累计容量超过可显示范围") : final.unreadable + final.unknownSizes > 0 ? tr("部分统计 · 有目录或大小暂不可读") : tr("统计完成")
            } catch {
                guard generation == token else { return }
                if let base { scan = base; scanFinished = true }
                scanMessage = Task.isCancelled ? tr("已停止 · 保留已统计的结果") : error.localizedDescription
            }
        }
    }
    func reveal(_ remote: URL) {
        guard let root = cloud.mountedPath, let endpoint = cloud.savedProfile?.endpoint else {
            showError(CloudFailure(tr("请先启用访达位置，再定位云端项目。"))); return
        }
        do {
            try DAVFiles.validateTarget(remote, under: endpoint)
            let local = remote.pathComponents.dropFirst(endpoint.pathComponents.count)
                .reduce(URL(fileURLWithPath: root)) { $0.appendingPathComponent($1) }
            NSWorkspace.shared.activateFileViewerSelecting([local])
        } catch { showError(error) }
    }
}
