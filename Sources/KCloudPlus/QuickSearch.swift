import AppKit
import Carbon.HIToolbox
import Combine
import CryptoKit
import QuickLook
import SwiftUI

/// Search is local. Only an explicit indexing action walks the selected DAV subtree.
actor SearchIndex {
    static let shared = SearchIndex()
    struct Cache: Codable {
        var captured = Date.distantPast
        var rows: [IndexHit] = []
        var partial = false
    }
    static func file(_ account: String) -> URL {
        let key = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("KCloud+/Search/" + key + ".json")
    }
    func cached(_ account: String) -> Cache {
        guard let data = try? Data(contentsOf: Self.file(account)), let result = try? JSONDecoder().decode(Cache.self, from: data) else { return Cache() }
        return result
    }
    enum Scope { case update, finder, listing([String]), tree([String]), remove([String]) }

    static func updated(_ old: Cache, entries: [IndexHit], truncated: Bool, scope: Scope) -> Cache {
        var seen = Set<String>()
        let ids = Set(entries.compactMap(\.finderID))
        var byPath: [String: IndexHit] = [:]
        for row in old.rows where row.visible { byPath[row.id] = row }
        var all: [IndexHit] = []
        for var row in entries where row.visible && seen.insert(row.id).inserted {
            let prior = byPath[row.id]
            switch scope {
            case .finder: break
            default:
                row.fromListing = true
                if let prior, prior.directory == row.directory, prior.size == row.size, prior.modified == row.modified,
                   prior.etag == nil || row.etag == nil || prior.etag == row.etag {
                    row.finderID = prior.finderID
                    row.pending = prior.pending
                    row.downloaded = prior.downloaded
                    row.held = prior.held
                }
            }
            all.append(row)
        }
        let folders = Set(entries.filter(\.directory).map(\.id))
        // A renamed or removed Finder folder can also own rows from a
        // previous app scan. Their IDs may never have appeared in Finder.
        let finderRefresh: Bool
        if case .finder = scope { finderRefresh = true } else { finderRefresh = false }
        let invalidParents = Set(old.rows.compactMap { row -> String? in
            guard row.directory, !folders.contains(row.id), let id = row.finderID,
                  ids.contains(id) || (finderRefresh && !truncated) else { return nil }
            return row.id
        })
        for row in old.rows where row.visible && !seen.contains(row.id) {
            if !invalidParents.isEmpty, row.parts.indices.dropFirst().contains(where: {
                invalidParents.contains(row.parts.prefix($0).joined(separator: "/"))
            }) { continue }
            if let id = row.finderID, ids.contains(id) { continue }
            if !truncated {
                switch scope {
                case .finder:
                    if row.finderID != nil || row.fromListing != true { continue }
                case .listing(let parent):
                    if row.parts.starts(with: parent), row.parts.count > parent.count {
                        let direct = row.parts.prefix(parent.count + 1).joined(separator: "/")
                        if row.parts.count == parent.count + 1 || !folders.contains(direct) { continue }
                    }
                case .tree(let root), .remove(let root):
                    if row.parts.starts(with: root) { continue }
                case .update: break
                }
            }
            if seen.insert(row.id).inserted { all.append(row) }
        }
        let clear: Bool
        if case .tree(let root) = scope, root.isEmpty { clear = true } else { clear = false }
        return Cache(captured: Date(), rows: Array(all.prefix(25_000)),
                     partial: (!clear && old.partial) || truncated || all.count > 25_000)
    }
    @discardableResult func merge(_ entries: [IndexHit], account: String, truncated: Bool = false,
                                  listing: [String]? = nil, scope: Scope = .update) -> Cache {
        if Task.isCancelled { return cached(account) }
        let result = Self.updated(cached(account), entries: entries, truncated: truncated,
                                  scope: listing.map(Scope.listing) ?? scope)
        let url = Self.file(account)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(result).write(to: url, options: .atomic)
        } catch { /* The in-memory result remains usable. */ }
        if keys.count > 25_000 { keys.removeAll() }
        return result
    }
    func clear(_ account: String) async throws {
        await SearchFolders.shared.stop(account)
        keys.removeAll()
        let path = Self.file(account)
        if FileManager.default.fileExists(atPath: path.path) { try FileManager.default.removeItem(at: path) }
    }
    static func initials(_ name: String) -> String {
        let latin = name.applyingTransform(.toLatin, reverse: false) ?? name
        return latin.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .components(separatedBy: CharacterSet.alphanumerics.inverted).compactMap(\.first).map(String.init).joined()
    }
    private var keys = [String: String]()
    func filtered(_ rows: [IndexHit], query: String, kind: Int, order: Int) throws -> [IndexHit] {
        let criteria = SearchCriteria(query)
        let words = criteria.terms
        var hits: [IndexHit] = []
        for row in rows where row.visible {
            try Task.checkCancellation()
            if kind == 1 && !row.directory || kind == 2 && row.directory || kind == 3 && (row.size ?? -1) < 100_000_000 { continue }
            guard criteria.matches(row) else { continue }
            if kind == 4 && row.downloaded != true || kind == 5 && row.held != true || kind == 6 && row.pending != true { continue }
            var match = true
            for word in words where !row.id.localizedStandardContains(word) {
                if word.utf8.allSatisfy({ (97...122).contains($0) }) {
                    if keys[row.name] == nil { keys[row.name] = Self.initials(row.name) }
                    if keys[row.name]?.contains(word) == true { continue }
                }
                match = false
                break
            }
            if match { hits.append(row) }
        }
        if order == 1 { hits.sort { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) } }
        if order == 2 { hits.sort { ($0.size ?? -1) > ($1.size ?? -1) } }
        return hits
    }
}

@MainActor final class SearchShortcut {
    private var key: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var change: AnyCancellable?
    private var perform: () -> Void = {}
    func install(_ action: @escaping () -> Void) {
        perform = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let context, let event else { return OSStatus(eventNotHandledErr) }
            var hot = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                    MemoryLayout<EventHotKeyID>.size, nil, &hot) == noErr, hot.signature == 0x4D4F4348, hot.id == 9 else {
                return OSStatus(eventNotHandledErr)
            }
            MainActor.assumeIsolated { Unmanaged<SearchShortcut>.fromOpaque(context).takeUnretainedValue().perform() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
        change = NetworkPolicy.shared.$shortcut.removeDuplicates().sink { [weak self] enabled in
            DispatchQueue.main.async { self?.register(enabled) }
        }
    }
    private func register(_ enabled: Bool) {
        if let key { UnregisterEventHotKey(key); self.key = nil }
        let policy = NetworkPolicy.shared
        policy.shortcutIssue = ""
        if enabled {
            let result = RegisterEventHotKey(UInt32(kVK_ANSI_M), UInt32(cmdKey | optionKey | shiftKey),
                EventHotKeyID(signature: 0x4D4F4348, id: 9), GetApplicationEventTarget(), 0, &key)
            if result != noErr || handler == nil { policy.shortcutIssue = tr("快捷键注册失败，请检查是否与其他应用冲突。") }
        }
    }
    func stop() {
        change = nil
        register(false)
        if let handler { RemoveEventHandler(handler); self.handler = nil }
    }
}

@MainActor enum SearchWindow {
    private static var panel: NSWindow?
    static func show(_ cloud: CloudModel) {
        let window = panel ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 630, height: 485),
                                      styleMask: [.closable,.titled,.resizable], backing: .buffered, defer: false)
        if panel == nil {
            window.title = tr("搜索云盘")
            window.minSize = NSSize(width: 550, height: 340)
            window.isReleasedWhenClosed = false
            window.center()
            panel = window
        }
        let content = NSHostingView(rootView: QuickSearch(cloud: cloud) { [weak window] in window?.orderOut(nil) })
        content.sizingOptions = []
        window.contentView = content
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}

@MainActor struct QuickSearch: View {
    @ObservedObject var cloud: CloudModel
    let close: () -> Void
    @ViewState private var cache = SearchIndex.Cache()
    @ViewState private var query = ""
    @ViewState private var kind = 0
    @ViewState private var order = 0
    @ViewState private var hits: [IndexHit] = []
    @ViewState private var id: String?
    @ViewState private var refreshing = false
    @ViewState private var warning = ""
    @ViewState private var preview: URL?
    @ViewState private var snapshot: ConflictSnapshot?
    @ViewState private var previewTask: Task<Void, Never>?
    @ObservedObject private var crawl = SearchFolders.shared
    @ViewState private var favorites: [SearchFavorite] = []
    @FocusState private var typing: Bool
    private var selected: IndexHit? { hits.first { $0.id == id } }
    private var key: String { "\(cloud.savedConnectionID ?? "")|\(cache.captured.timeIntervalSinceReferenceDate)|\(kind)|\(order)|\(query)" }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").font(.title2).foregroundStyle(Workbench.accent)
                TextField(tr("搜索文件名、路径、拼音或 type:pdf size:>5MB"), text: $query).textFieldStyle(.plain).font(.system(size: 16))
                    .focused($typing).onSubmit { reveal() }
                    .onKeyPress(.downArrow) { move(1); return .handled }
                    .onKeyPress(.upArrow) { move(-1); return .handled }
                if !query.isEmpty { Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).help(tr("清除搜索")) }
                bookmarks
                Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                    .help(tr("读取访达已缓存的目录信息")).disabled(refreshing)
            }.padding(16)
            Divider()
            HStack {
                Picker(tr("项目"), selection: $kind) {
                    Text(tr("全部项目")).tag(0); Text(tr("文件夹")).tag(1); Text(tr("文件")).tag(2); Text("≥100 MB").tag(3)
                    Divider()
                    Text(tr("已下载")).tag(4); Text(tr("已保留")).tag(5); Text(tr("待同步")).tag(6)
                }.labelsHidden().frame(width: 116)
                Menu(tr("索引目录")) {
                    Button(tr("选择访达目录…")) { crawl.select(cloud) }.disabled(!cloud.nativeFinderEnabled || crawl.worker != nil)
                    Button(tr("整个授权目录…")) { crawl.start([], in: cloud) }.disabled(crawl.worker != nil || cloud.savedConnectionID == nil)
                    if let selected, selected.directory {
                        Button(tr("索引所选目录…")) { crawl.start(selected.parts, in: cloud) }.disabled(crawl.worker != nil)
                    }
                }.fixedSize()
                Spacer()
                if refreshing { ProgressView().controlSize(.small) }
                Picker(tr("排序"), selection: $order) { Text(tr("默认顺序")).tag(0); Text(tr("最近修改")).tag(1); Text(tr("最大在前")).tag(2) }
                    .labelsHidden().frame(width: 116)
            }.padding(.horizontal, 16).padding(.vertical, 9)
            if crawl.account == cloud.savedConnectionID && !crawl.progress.isEmpty {
                HStack {
                    if crawl.worker != nil { ProgressView().controlSize(.mini) }
                    Text(crawl.progress).font(Workbench.note).lineLimit(2)
                    Spacer()
                    if let account = cloud.savedConnectionID, crawl.worker != nil {
                        Button(tr("停止")) { crawl.stop(account) }.mochiSecondaryControl().controlSize(.small)
                    }
                }.foregroundStyle(Workbench.stone).padding(.horizontal, 16).padding(.bottom, 8)
            }
            ScrollViewReader { reader in
                List(hits.prefix(300), selection: $id) { entry in
                    HStack(spacing: 10) {
                        FileGlyph(name: entry.name, directory: entry.directory, side: 26)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.name).font(Workbench.label).lineLimit(1).truncationMode(.middle)
                            Text(entry.parts.dropLast().joined(separator: " / ").isEmpty ? tr("123云盘") : entry.parts.dropLast().joined(separator: " / "))
                                .font(Workbench.meta).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        if entry.pending == true { Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(Workbench.warning).help(tr("待同步")) }
                        if entry.held == true { Image(systemName: "pin.fill").foregroundStyle(Workbench.accent).help(tr("已保留")) }
                        if entry.downloaded == true { Image(systemName: "checkmark.circle").foregroundStyle(Workbench.verified).help(tr("已下载")) }
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(entry.size.map(WorkspaceFormat.bytes) ?? "—")
                            if let date = entry.modified { Text(date.formatted(date: .abbreviated, time: .omitted)).foregroundStyle(.secondary) }
                        }.font(Workbench.meta.monospacedDigit())
                    }.contentShape(Rectangle()).padding(.vertical, 3).tag(entry.id)
                     .contextMenu {
                        Button(tr("复制相对路径")) { Self.copy(entry) }
                        if entry.directory {
                            Button(tr("索引此目录…")) { crawl.start(entry.parts, in: cloud) }.disabled(crawl.worker != nil)
                        }
                     }
                }.listStyle(.inset).scrollContentBackground(.hidden)
                 .onChange(of: id) { _, value in if let value { reader.scrollTo(value) } }
                 .onKeyPress(.space) { startPreview(); return .handled }
                 .onKeyPress(.return) { reveal(); return .handled }
                 .overlay { if hits.isEmpty && !refreshing {
                    Text(cache.rows.isEmpty ? tr("在访达或应用中浏览云盘后，点刷新读取本机索引。") : tr("本机索引中没有匹配的项目")).foregroundStyle(.secondary)
                 } }
            }
            Divider()
            footer
        }
        .background(Workbench.background)
        .onAppear { typing = true }
        .task(id: cloud.savedConnectionID) { await load() }
        .onChange(of: crawl.revision) { _, _ in
            guard let account = cloud.savedConnectionID, account == crawl.account else { return }
            Task {
                let latest = await SearchIndex.shared.cached(account)
                if account == cloud.savedConnectionID { cache = latest }
            }
        }
        .task(id: key) {
            do {
                try await Task.sleep(for: .milliseconds(130))
                let result = try await SearchIndex.shared.filtered(cache.rows, query: query, kind: kind, order: order)
                guard !Task.isCancelled else { return }
                hits = result; id = result.first?.id
            } catch {}
        }
        .onExitCommand { close() }
        .quickLookPreview($preview)
        .onDisappear { previewTask?.cancel(); snapshot = nil }
    }
    private var bookmarks: some View {
        let choice = SearchFavorite(text: query.trimmingCharacters(in: .whitespacesAndNewlines), kind: kind, order: order)
        return Menu {
            Button(tr("收藏当前搜索")) {
                guard let account = cloud.savedConnectionID else { return }
                favorites.insert(choice, at: 0)
                SearchFavorite.store(favorites, account: account)
            }.disabled(choice.label.isEmpty || favorites.contains { $0.label == choice.label } || favorites.count >= 40 || cloud.savedConnectionID == nil)
            if !favorites.isEmpty {
                Divider()
                ForEach(favorites) { saved in
                    Button(saved.label) { query = saved.text; kind = saved.kind; order = saved.order }
                }
                Divider()
                Menu(tr("移除收藏")) {
                    ForEach(favorites) { saved in
                        Button(saved.label) {
                            guard let account = cloud.savedConnectionID else { return }
                            favorites.removeAll { $0.id == saved.id }
                            SearchFavorite.store(favorites, account: account)
                        }
                    }
                }
            }
            Divider()
            Button(tr("查找大型视频")) { query = "type:mp4,mov,mkv size:>500MB"; kind = 0; order = 2 }
            Button(tr("最近 7 天的文档")) { query = tr("type:doc,docx,pdf,xls,xlsx,ppt,pptx 最近7天"); kind = 0; order = 1 }
        } label: {
            Image(systemName: favorites.contains { $0.label == choice.label } ? "star.fill" : "star")
        }.menuStyle(.borderlessButton).fixedSize().help(tr("收藏搜索和常用条件"))
    }

    private var footer: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(warning.isEmpty ? tr("匹配 \(hits.count) 项\(hits.count > 300 ? tr(" · 显示前 300 项") : "")") : warning)
                    .foregroundStyle(warning.isEmpty ? Workbench.ink : Workbench.warning).lineLimit(2)
                if cache.captured != .distantPast {
                    Text(tr("本机\(cache.partial ? tr("部分") : "")索引 · \(cache.captured.formatted()) · 路径可能已变动"))
                        .foregroundStyle(.secondary).lineLimit(1)
                }
            }.font(Workbench.meta)
            Spacer()
            Button(tr("预览")) { startPreview() }.disabled(selected?.directory != false).help(tr("选中列表后按空格预览，会下载内容"))
            Button(tr("在访达定位")) { reveal() }.buttonStyle(MochiButtonStyle()).disabled(selected == nil || !cloud.nativeFinderEnabled)
        }.padding(14)
    }
    private func move(_ step: Int) {
        guard !hits.isEmpty else { return }
        let current = hits.firstIndex(where: { $0.id == id }) ?? 0
        id = hits[max(0, min(299, hits.count - 1, current + step))].id
    }
    private func load() async {
        refreshing = true
        defer { refreshing = false }
        favorites = []; warning = ""; id = nil; hits = []; cache = .init(); preview = nil; snapshot = nil; previewTask?.cancel()
        guard let account = cloud.savedConnectionID else { warning = tr("请先设置连接"); return }
        favorites = SearchFavorite.read(account)
        let saved = await SearchIndex.shared.cached(account)
        guard cloud.savedConnectionID == account, !Task.isCancelled else { return }
        cache = saved
        if cloud.nativeFinderEnabled {
            do {
                let reply = try await NativeProviderHost.library(account: account, includeIndex: true)
                guard cloud.savedConnectionID == account, !Task.isCancelled else { return }
                let updated = await SearchIndex.shared.merge(reply.rows, account: account, truncated: reply.truncated, scope: .finder)
                if cloud.savedConnectionID == account && !Task.isCancelled { cache = updated }
            } catch { warning = tr("访达暂不可用，显示上次索引") }
        }
    }
    static func copy(_ hit: IndexHit) {
        guard hit.visible else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(hit.id, forType: .string)
    }
    private func reveal() {
        guard let hit = selected, hit.visible, cloud.nativeFinderEnabled, let root = cloud.mountedPath,
              let account = cloud.savedConnectionID else { return }
        previewTask?.cancel()
        previewTask = Task {
            do {
                warning = tr("正在确认位置…")
                let c = try cloud.accessCredentials()
                guard c.connectionID == account else { throw FileCacheError.remoteChanged }
                let remote = try hit.parts.reduce(c.endpoint) { try DAVFiles.safeChildURL(endpoint: c.endpoint, directory: $0, name: $1) }
                let live = try await DAVFiles.metadata(at: remote, credentials: c, timeout: 15)
                guard account == cloud.savedConnectionID, !Task.isCancelled else { return }
                guard let live else {
                    let updated = await SearchIndex.shared.merge([], account: account, scope: .remove(hit.parts))
                    if account == cloud.savedConnectionID { cache = updated; warning = tr("云端已找不到此位置，已移除旧索引。") }
                    return
                }
                guard hit.accepts(live) else { throw CloudFailure(tr("此路径的内容已变化，请先更新目录索引。")) }
                let rules = try await NativeProviderHost.protectedTrash(account: account, .init(action: .rules))
                guard account == cloud.savedConnectionID, cloud.mountedPath == root, !Task.isCancelled else { return }
                let target = try BrowserSafety.finderSelection(hit.parts, in: URL(fileURLWithPath: root), rules: rules)
                NSWorkspace.shared.activateFileViewerSelecting([target])
                warning = ""
            } catch { if !Task.isCancelled && account == cloud.savedConnectionID { warning = error.localizedDescription } }
        }
    }
    private func startPreview() {
        guard let hit = selected, !hit.directory, hit.visible, let key = cloud.savedConnectionID else { return }
        if NetworkPolicy.shared.deferBackground || (hit.size ?? .max) > 50_000_000 {
            let alert = NSAlert()
            alert.messageText = tr("下载临时副本进行预览？")
            alert.informativeText = hit.size.map(WorkspaceFormat.bytes) ?? tr("文件大小未知")
            alert.addButton(withTitle: tr("取消")); alert.addButton(withTitle: tr("下载并预览"))
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        previewTask?.cancel()
        previewTask = Task {
            do {
                let c = try cloud.accessCredentials()
                guard c.connectionID == key else { throw FileCacheError.remoteChanged }
                let url = try hit.parts.reduce(c.endpoint) { try DAVFiles.safeChildURL(endpoint: c.endpoint, directory: $0, name: $1) }
                guard let live = try await DAVFiles.metadata(at: url, credentials: c), !live.isDirectory,
                      hit.accepts(live) else { throw FileCacheError.remoteChanged }
                warning = tr("正在读取预览…")
                let result = try await ConflictSnapshot.read(live, using: c)
                guard !Task.isCancelled, cloud.savedConnectionID == key else { return }
                warning = ""; snapshot = result; preview = result.file
            } catch { if !Task.isCancelled, key == cloud.savedConnectionID { warning = error.localizedDescription } }
        }
    }
}

private extension IndexHit {
    func accepts(_ live: DAVEntry) -> Bool {
        guard live.name == name, live.isDirectory == directory else { return false }
        if let etag, live.etag != etag { return false }
        if let modified, live.modifiedAt != modified { return false }
        if !directory, let size, live.size != size { return false }
        return true
    }
}
