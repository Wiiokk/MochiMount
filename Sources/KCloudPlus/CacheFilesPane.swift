import AppKit
import SwiftUI

@MainActor
final class CacheShelf: ObservableObject {
    enum Action: Equatable { case open, offlineOpen, pin, pinLocal, unpin, evict }
    @Published private(set) var files: [LocalCacheStatus] = []
    @Published private(set) var readError: String?
    private var reloadID = UUID()
    @Published private(set) var workingURL: URL?
    @Published private(set) var bytesDone: Int64 = 0
    @Published private(set) var totalBytes: Int64?
    @Published private(set) var message = ""
    private var indexed: [URL: LocalCacheStatus] = [:]
    private var generation = UUID()
    private var operation: Task<Void, Never>?
    @Published private(set) var activeDownloadID: UUID?

    func reset() {
        operation?.cancel()
        operation = nil
        generation = UUID()
        activeDownloadID = nil
        files = []
        indexed = [:]
        readError = nil
        workingURL = nil
        message = ""
    }

    func status(for entry: DAVEntry) -> LocalCacheStatus? {
        indexed[entry.url]
    }

    func reload(_ model: CloudModel) async {
        let ticket = generation
        let request = UUID()
        reloadID = request
        guard let account = model.savedConnectionID else { reset(); return }
        do {
            let credentials = try model.accessCredentials()
            let stored = try await LocalFileCache.shared.stored(credentials: credentials)
            guard request == reloadID, ticket == generation, account == model.savedConnectionID, !Task.isCancelled else { return }
            readError = nil
            indexed = Dictionary(stored.map { ($0.entry.url, $0) }, uniquingKeysWith: { first, _ in first })
            files = indexed.values.sorted { $0.lastAccess > $1.lastAccess }
        } catch {
            guard request == reloadID, ticket == generation, account == model.savedConnectionID, !Task.isCancelled else { return }
            readError = error.localizedDescription
        }
    }

    @discardableResult
    func perform(_ action: Action, entry: DAVEntry, model: CloudModel, workspace: WorkspaceModel? = nil,
                 resuming id: UUID? = nil) -> Bool {
        guard workingURL == nil, !entry.isDirectory, let account = model.savedConnectionID else { return false }
        if let id, workspace?.beginDownloadResume(id: id, account: account) != true { return false }
        let ticket = UUID()
        let transferID = id ?? ticket
        generation = ticket
        workingURL = entry.url
        activeDownloadID = id
        bytesDone = 0
        totalBytes = nil
        message = ""
        operation = Task { [self, workspace] in
            defer {
                if generation == ticket { workingURL = nil; activeDownloadID = nil; operation = nil }
                workspace?.finishCancelledDownloadIfActive(id: transferID, account: account, name: entry.name)
            }
            let profile = model.savedProfile
            do {
                let credentials = try model.accessCredentials()
                let manager = LocalFileCache.shared
                var opened: URL?
                switch action {
                case .open, .pin:
                    let result = try await manager.obtain(entry, credentials: credentials, pin: action == .pin, transferID: transferID,
                        willDownload: { @MainActor [weak self] total in
                            guard let self, self.generation == ticket else { return }
                            self.activeDownloadID = transferID
                            self.totalBytes = total
                            workspace?.recordDownload(id: transferID, account: account, name: entry.name, state: .running,
                                                      bytesDone: 0, totalBytes: total, entry: entry, pin: action == .pin)
                            workspace?.registerDownloadCancellation(id: transferID) { [weak self] in
                                if self?.generation == ticket { self?.cancel() }
                            }
                        }) { [weak self] done, total in
                        Task { @MainActor [weak self] in
                            guard let self, self.generation == ticket, self.workingURL == entry.url else { return }
                            self.bytesDone = done == 0 ? 0 : max(self.bytesDone, done)
                            self.totalBytes = total ?? self.totalBytes
                            if self.activeDownloadID == transferID {
                                workspace?.recordDownload(id: transferID, account: account, name: entry.name, state: .running,
                                                          bytesDone: self.bytesDone, totalBytes: self.totalBytes)
                            }
                        }
                    }
                    if generation == ticket, activeDownloadID == transferID {
                        // obtain() returns only after length, version and local publication checks.
                        let verified = (try? result.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
                        let bytes = verified ?? totalBytes ?? bytesDone
                        workspace?.recordDownload(id: transferID, account: account, name: entry.name, state: .succeeded,
                                                  bytesDone: bytes, totalBytes: verified ?? totalBytes, message: tr("已保存到应用离线库"))
                        activeDownloadID = nil
                    }
                    if action == .open { opened = result }
                case .pinLocal:
                    try await manager.setPinned(true, entry: entry, credentials: credentials)
                case .offlineOpen:
                    opened = try await manager.openCached(entry, credentials: credentials)
                case .unpin:
                    try await manager.setPinned(false, entry: entry, credentials: credentials)
                case .evict:
                    try await manager.evict(entry, credentials: credentials)
                }
                try Task.checkCancellation()
                guard account == model.savedConnectionID, generation == ticket else { return }
                if let opened, !NSWorkspace.shared.open(opened) { throw CloudFailure(tr("macOS 无法打开本地副本。")) }
                if action == .evict { message = tr("已释放该文件的本地副本。") }
                await reload(model)
            } catch {
                let cancelled = Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
                if cancelled, workspace?.isPausingDownload(id: transferID, account: account) != true, let profile {
                    // The transfer task is already cancelled; an independent cleanup can still acquire the per-item lock.
                    await Task {
                        try? await LocalFileCache.shared.discardPartial(transferID, url: entry.url, account: account,
                                                                      endpoint: profile.endpoint, username: profile.username)
                    }.value
                }
                guard account == model.savedConnectionID, generation == ticket else { return }
                if activeDownloadID == transferID {
                    workspace?.recordDownload(id: transferID, account: account, name: entry.name, state: cancelled ? .cancelled : .failed,
                                              bytesDone: bytesDone, totalBytes: totalBytes,
                                              message: cancelled ? tr("已取消下载") : error.localizedDescription)
                    activeDownloadID = nil
                }
                if !cancelled { message = error.localizedDescription }
            }
        }
        if id != nil {
            workspace?.registerDownloadCancellation(id: transferID) { [weak self] in
                if self?.generation == ticket { self?.cancel() }
            }
        }
        return true
    }

    func cancel() { operation?.cancel() }
}

struct CacheOperationBar: View {
    @ObservedObject var cache: CacheShelf
    var workspace: WorkspaceModel?

    var body: some View {
        if cache.workingURL != nil {
            HStack(spacing: 8) {
                if let id = cache.activeDownloadID, let job = workspace?.jobs.first(where: { $0.id == id }) {
                    TransferMeter(job: job, compact: true)
                } else {
                    ProgressView().controlSize(.small)
                    Text(tr("正在处理本地副本")).font(.caption)
                }
                if cache.activeDownloadID == nil && (cache.bytesDone > 0 || cache.totalBytes != nil) {
                    Text(WorkspaceFormat.bytes(cache.bytesDone) + (cache.totalBytes.map { " / " + WorkspaceFormat.bytes($0) } ?? ""))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer()
                Button(tr("取消")) { cache.cancel() }.controlSize(.small)
            }.padding(.horizontal, 13).padding(.vertical, 7)
        } else if !cache.message.isEmpty {
            Label(cache.message, systemImage: "info.circle").font(.caption)
                .textSelection(.enabled).padding(.horizontal, 13).padding(.vertical, 7)
        }
    }
}

@MainActor
private final class OfflineViewState: ObservableObject {
    @Published var selected: URL?
    @Published var evict: DAVEntry?
    @Published var pinnedOnly = false
}

@MainActor
struct OfflineFilesPane: View {
    @ObservedObject var model: CloudModel
    @ObservedObject var workspace: WorkspaceModel
    @ObservedObject var cache: CacheShelf
    let configure: () -> Void
    let showUploadChecks: () -> Void
    @StateObject private var state = OfflineViewState()

    private var items: [LocalCacheStatus] { state.pinnedOnly ? cache.files.filter(\.isPinned) : cache.files }
    private var selected: LocalCacheStatus? { items.first { $0.entry.url == state.selected } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Picker(tr("副本范围"), selection: $state.pinnedOnly) {
                    Text(tr("全部副本")).tag(false)
                    Text(tr("长期保留")).tag(true)
                }.labelsHidden().mochiAdaptivePicker()
                Spacer()
                Button(action: showUploadChecks) { Label(tr("上传确认"), systemImage: "checkmark.icloud") }
                    .mochiSecondaryControl().disabled(!model.isConfigured)
                Button(tr("打开副本")) {
                    if let selected { cache.perform(.offlineOpen, entry: selected.entry, model: model) }
                }.disabled(selected == nil || cache.workingURL != nil)
                Button { Task { await cache.reload(model) } } label: { Image(systemName: "arrow.clockwise") }
                    .mochiSecondaryControl().help(tr("重新读取本地索引")).accessibilityLabel(tr("刷新离线副本"))
            }.mochiListToolbar()
            Divider().mochiTrayEdge()
            if let error = cache.readError, !items.isEmpty {
                Label(tr("刷新失败，显示上次读取的副本。"), systemImage: "exclamationmark.circle")
                    .font(Workbench.note).foregroundStyle(Workbench.warning).padding(12).help(error)
            }
            if let error = cache.readError, items.isEmpty {
                WorkspacePlaceholder(symbol: "internaldrive", title: tr("暂时无法读取离线库"), detail: error) {
                    Button(tr("重新读取")) { Task { await cache.reload(model) } }.mochiSecondaryControl()
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if items.isEmpty {
                WorkspacePlaceholder(symbol: "internaldrive", title: model.isConfigured ? (state.pinnedOnly ? tr("尚无长期保留的文件") : tr("应用离线库为空")) : tr("连接账号以查看副本"),
                                     detail: model.isConfigured ? tr("在云端文件中选择“保留到应用离线库”，断网后可从这里打开。") : tr("离线副本按连接账号分开存储。")) {
                    if !model.isConfigured { Button(tr("连接管理"), action: configure) }
                    else {
                        Button { model.pendingPage = "storage" } label: {
                            Label(workspace.finderDiskUsage.map { tr("访达下载 ") + WorkspaceFormat.bytes($0.totalBytes) + tr(" · 前往管理") } ?? tr("管理访达下载"), systemImage: "externaldrive")
                        }.mochiSecondaryControl()
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(items, id: \.entry.url, selection: $state.selected) { file in
                    HStack(spacing: 10) {
                        FileGlyph(name: file.entry.name, directory: false, side: 27)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(file.entry.name).lineLimit(1).truncationMode(.middle)
                            Text(file.isPinned ? tr("长期保留") : tr("临时副本"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(WorkspaceFormat.bytes(file.byteCount)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        if file.isPinned { Image(systemName: "pin.fill").font(.caption).foregroundStyle(Workbench.accent) }
                    }.padding(.vertical, 3).tag(file.entry.url)
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .contextMenu(forSelectionType: URL.self) { ids in
                    if let file = items.first(where: { ids.contains($0.entry.url) }) {
                        Button(tr("打开应用副本")) { cache.perform(.offlineOpen, entry: file.entry, model: model) }
                        Button(tr("在访达中显示副本文件")) { NSWorkspace.shared.activateFileViewerSelecting([file.url]) }
                        Button(file.isPinned ? tr("取消长期保留") : tr("长期保留")) {
                            cache.perform(file.isPinned ? .unpin : .pinLocal, entry: file.entry, model: model)
                        }
                        Divider()
                        Button(tr("释放本地空间…")) { state.evict = file.entry }
                    }
                } primaryAction: { ids in
                    if let file = items.first(where: { ids.contains($0.entry.url) }) {
                        cache.perform(.offlineOpen, entry: file.entry, model: model)
                    }
                }
                if let file = selected {
                    Divider().mochiTrayEdge()
                    HStack(spacing: 15) {
                        WorkbenchDatum(title: tr("最近打开"), value: WorkspaceFormat.date(file.lastAccess))
                        WorkbenchDatum(title: tr("保留期限"), value: file.isPinned ? tr("长期保留") : WorkspaceFormat.date(file.expiresAt))
                        Button(file.isPinned ? tr("取消长期保留") : tr("长期保留")) { cache.perform(file.isPinned ? .unpin : .pinLocal, entry: file.entry, model: model) }
                        Button(tr("释放空间…")) { state.evict = file.entry }
                    }.disabled(cache.workingURL != nil)
                    .padding(.horizontal, 18).padding(.vertical, 12).background(Workbench.background)
                }
            }
            CacheOperationBar(cache: cache, workspace: workspace)
            Divider().mochiTrayEdge()
            HStack {
                Text(cache.readError == nil ? tr("\(items.count) 个副本") : tr("副本数量待核实"))
                Spacer()
                Text(tr("临时副本闲置 24 小时后可清理。访达下载由 macOS 单独管理。"))
            }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 18).padding(.vertical, 7)
        }
        .mochiCollectionTray()
        .task(id: model.savedConnectionID) { await cache.reload(model) }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("KCloudOfflineFilesChanged"))) { _ in Task { await cache.reload(model) } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await cache.reload(model) } }
        .alert(tr("释放本地副本？"), isPresented: Binding(get: { state.evict != nil }, set: { if !$0 { state.evict = nil } }), presenting: state.evict) { entry in
            Button(tr("取消"), role: .cancel) {}
            Button(tr("释放"), role: .destructive) { cache.perform(.evict, entry: entry, model: model) }
        } message: { entry in Text(tr("将移除“\(entry.name)”的本机副本。云端文件会保留。")) }
    }
}
