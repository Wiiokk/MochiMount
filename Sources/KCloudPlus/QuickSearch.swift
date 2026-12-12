import AppKit
import Carbon.HIToolbox
import Combine
import CryptoKit
import QuickLook
import SwiftUI

/// A cache of metadata already received. Searching never enumerates a remote tree.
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
    @discardableResult func merge(_ entries: [IndexHit], account: String, truncated: Bool = false) -> Cache {
        var seen = Set<String>()
        let old = cached(account)
        let all = (entries + old.rows).filter { $0.visible && seen.insert($0.id).inserted }
        let result = Cache(captured: Date(), rows: Array(all.prefix(25000)), partial: old.partial || truncated || all.count > 25000)
        let url = Self.file(account)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(result).write(to: url, options: .atomic)
        } catch { /* The in-memory result remains usable. */ }
        keys = keys.filter { seen.contains($0.key) }
        return result
    }
    func clear(_ account: String) throws {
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
        let words = query.lowercased().split(separator: " ").map(String.init)
        var hits: [IndexHit] = []
        for row in rows where row.visible {
            try Task.checkCancellation()
            if kind == 1 && !row.directory || kind == 2 && row.directory || kind == 3 && (row.size ?? -1) < 100_000_000 { continue }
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
            if result != noErr || handler == nil { policy.shortcutIssue = "快捷键注册失败，请检查是否与其他应用冲突。" }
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
            window.title = "搜索云盘"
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
    @FocusState private var typing: Bool
    private var selected: IndexHit? { hits.first { $0.id == id } }
    private var key: String { "\(cloud.savedConnectionID ?? "")|\(cache.captured.timeIntervalSinceReferenceDate)|\(kind)|\(order)|\(query)" }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").font(.title2).foregroundStyle(Workbench.accent)
                TextField("文件名、路径、后缀或拼音首字母", text: $query).textFieldStyle(.plain).font(.system(size: 16))
                    .focused($typing).onSubmit { reveal() }
                    .onKeyPress(.downArrow) { move(1); return .handled }
                    .onKeyPress(.upArrow) { move(-1); return .handled }
                if !query.isEmpty { Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).help("清除搜索") }
                Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                    .help("读取访达已缓存的目录信息").disabled(refreshing)
            }.padding(16)
            Divider()
            HStack {
                Picker("项目", selection: $kind) {
                    Text("全部").tag(0); Text("文件夹").tag(1); Text("文件").tag(2); Text("≥100 MB").tag(3)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                if refreshing { ProgressView().controlSize(.small) }
                Picker("排序", selection: $order) { Text("默认顺序").tag(0); Text("最近修改").tag(1); Text("最大在前").tag(2) }
                    .labelsHidden().frame(width: 116)
            }.padding(.horizontal, 16).padding(.vertical, 9)
            ScrollViewReader { reader in
                List(hits.prefix(300), selection: $id) { entry in
                    HStack(spacing: 10) {
                        FileGlyph(name: entry.name, directory: entry.directory, side: 26)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.name).font(Workbench.label).lineLimit(1).truncationMode(.middle)
                            Text(entry.parts.dropLast().joined(separator: " / ").isEmpty ? "123云盘" : entry.parts.dropLast().joined(separator: " / "))
                                .font(Workbench.meta).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(entry.size.map(WorkspaceFormat.bytes) ?? "—")
                            if let date = entry.modified { Text(date.formatted(date: .abbreviated, time: .omitted)).foregroundStyle(.secondary) }
                        }.font(Workbench.meta.monospacedDigit())
                    }.contentShape(Rectangle()).padding(.vertical, 3).tag(entry.id)
                     .contextMenu { Button("复制相对路径") { Self.copy(entry) } }
                }.listStyle(.inset).scrollContentBackground(.hidden)
                 .onChange(of: id) { _, value in if let value { reader.scrollTo(value) } }
                 .onKeyPress(.space) { startPreview(); return .handled }
                 .onKeyPress(.return) { reveal(); return .handled }
                 .overlay { if hits.isEmpty && !refreshing {
                    Text(cache.rows.isEmpty ? "在访达或应用中浏览云盘后，点刷新读取本机索引。" : "本机索引中没有匹配的项目").foregroundStyle(.secondary)
                 } }
            }
            Divider()
            footer
        }
        .background(Workbench.background)
        .onAppear { typing = true }
        .task(id: cloud.savedConnectionID) { await load() }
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
    private var footer: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(warning.isEmpty ? "匹配 \(hits.count) 项\(hits.count > 300 ? " · 显示前 300 项" : "")" : warning)
                    .foregroundStyle(warning.isEmpty ? Workbench.ink : Workbench.warning).lineLimit(2)
                if cache.captured != .distantPast {
                    Text("本机\(cache.partial ? "部分" : "")索引 · \(cache.captured.formatted()) · 路径可能已变动")
                        .foregroundStyle(.secondary).lineLimit(1)
                }
            }.font(Workbench.meta)
            Spacer()
            Button("预览") { startPreview() }.disabled(selected?.directory != false).help("选中列表后按空格预览，会下载内容")
            Button("在访达定位") { reveal() }.buttonStyle(MochiButtonStyle()).disabled(selected == nil || !cloud.nativeFinderEnabled)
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
        warning = ""; id = nil; hits = []; cache = .init(); preview = nil; snapshot = nil; previewTask?.cancel()
        guard let account = cloud.savedConnectionID else { warning = "请先设置连接"; return }
        let saved = await SearchIndex.shared.cached(account)
        guard cloud.savedConnectionID == account, !Task.isCancelled else { return }
        cache = saved
        if cloud.nativeFinderEnabled {
            do {
                let reply = try await NativeProviderHost.library(account: account, includeIndex: true)
                guard cloud.savedConnectionID == account, !Task.isCancelled else { return }
                let updated = await SearchIndex.shared.merge(reply.rows, account: account, truncated: reply.truncated)
                if cloud.savedConnectionID == account && !Task.isCancelled { cache = updated }
            } catch { warning = "访达暂不可用，显示上次索引" }
        }
    }
    static func copy(_ hit: IndexHit) {
        guard hit.visible else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(hit.id, forType: .string)
    }
    private func reveal() {
        guard let hit = selected, hit.visible, cloud.nativeFinderEnabled, let root = cloud.mountedPath else { return }
        let target = hit.parts.reduce(URL(fileURLWithPath: root)) { $0.appendingPathComponent($1) }
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }
    private func startPreview() {
        guard let hit = selected, !hit.directory, hit.visible, let key = cloud.savedConnectionID else { return }
        if NetworkPolicy.shared.deferBackground || (hit.size ?? .max) > 50_000_000 {
            let alert = NSAlert()
            alert.messageText = "下载临时副本进行预览？"
            alert.informativeText = hit.size.map(WorkspaceFormat.bytes) ?? "文件大小未知"
            alert.addButton(withTitle: "取消"); alert.addButton(withTitle: "下载并预览")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        previewTask?.cancel()
        previewTask = Task {
            do {
                let c = try cloud.accessCredentials()
                guard c.connectionID == key else { throw FileCacheError.remoteChanged }
                let url = try hit.parts.reduce(c.endpoint) { try DAVFiles.safeChildURL(endpoint: c.endpoint, directory: $0, name: $1) }
                guard let live = try await DAVFiles.metadata(at: url, credentials: c), !live.isDirectory,
                      live.size == hit.size, live.modifiedAt == hit.modified else { throw FileCacheError.remoteChanged }
                warning = "正在读取预览…"
                let result = try await ConflictSnapshot.read(live, using: c)
                guard !Task.isCancelled, cloud.savedConnectionID == key else { return }
                warning = ""; snapshot = result; preview = result.file
            } catch { if !Task.isCancelled { warning = error.localizedDescription } }
        }
    }
}
