import AppKit
import SwiftUI

private extension CloudRemoteEntry {
    var sortSize: Int64 { size ?? -1 }
    var sortModified: Date { modified ?? .distantPast }
    var sortCreated: Date { created ?? .distantPast }
}

@MainActor
private final class FileBrowserState: ObservableObject {
    @Published var selectedID: CloudRemoteEntry.ID?
    @Published var filter = ""
    @Published var sortOrder = [KeyPathComparator(\CloudRemoteEntry.name, comparator: .localizedStandard)]
    @Published var rows: [CloudRemoteEntry] = []
    @Published var folderName = ""
    @Published var isCreatingFolder = false
    @Published var deletionNotice = ""
    @Published var checkingDeletion = false
    @Published var pendingDelete: CloudRemoteEntry?
    @Published var info: CloudRemoteEntry?
    @Published var dropTarget = false
    @Published var pendingFiles: [URL] = []
    @Published var intendedDirectory: URL?
    @Published var intendedAccount: String?
    @Published var showingAccountCapacity = false
    @Published var inspectorOverride: Bool?
    @Published var evict: DAVEntry?

    func updateRows(_ entries: [CloudRemoteEntry]) {
        let filtered = filter.isEmpty ? entries : entries.filter { $0.name.localizedCaseInsensitiveContains(filter) }
        let sorted = filtered.sorted(using: sortOrder)
        rows = sorted.filter(\.isDirectory) + sorted.filter { !$0.isDirectory }
        if let selectedID, !rows.contains(where: { $0.id == selectedID }) { self.selectedID = nil }
    }
}

enum WorkspaceFormat {
    static func bytes(_ value: Int64?) -> String {
        guard let value, value >= 0 else { return "—" }
        return value == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    static func date(_ value: Date?) -> String {
        value?.formatted(date: .numeric, time: .shortened) ?? "—"
    }

    static func tableDate(_ value: Date?) -> String {
        guard let value else { return "—" }
        if Calendar.current.isDate(value, equalTo: Date(), toGranularity: .year) {
            return value.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
        }
        return value.formatted(date: .numeric, time: .omitted)
    }
}

@MainActor
struct RemoteFilesPane: View {
    @ObservedObject var model: CloudModel
    @ObservedObject var workspace: WorkspaceModel
    @ObservedObject var cache: CacheShelf
    let configure: () -> Void
    let showTransfers: () -> Void
    @ViewState private var sourceMode = UploadSourceMode.current
    @ViewState private var scheduling = false
    @ViewState private var scheduledAt = Date().addingTimeInterval(3600)
    @StateObject private var browser = FileBrowserState()

    private var canWrite: Bool { model.isConfigured && workspace.listingConfirmed && !model.savedReadOnly && !workspace.busy }
    private var selected: CloudRemoteEntry? {
        guard let id = browser.selectedID else { return nil }
        return workspace.entries.first { $0.id == id }
    }

    var body: some View {
        Group {
            if model.isConfigured {
                browserContent
            } else {
                WorkspacePlaceholder(symbol: "folder.badge.person.crop", title: tr("连接 123 云盘"),
                                     detail: tr("保存 WebDAV 账号后，即可在这里浏览授权目录。")) {
                    Button(tr("设置连接"), action: configure).buttonStyle(MochiButtonStyle())
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .mochiCollectionTray()
            }
        }
        .task(id: model.savedConnectionID) {
            if model.isConfigured { workspace.refresh(); await cache.reload(model) }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("KCloudOfflineFilesChanged"))) { _ in
            Task { await cache.reload(model) }
        }
        .sheet(isPresented: $scheduling) {
            VStack(alignment: .leading, spacing: 12) {
                Text(tr("定时上传")).font(Workbench.title)
                DatePicker(tr("最早开始时间"), selection: $scheduledAt, in: Date()..., displayedComponents: [.date,.hourAndMinute])
                Picker(tr("文件版本"), selection: $sourceMode) {
                    ForEach(UploadSourceMode.allCases, id: \.self) { Text(MochiLanguage.label($0.rawValue)).tag($0) }
                }.pickerStyle(.segmented)
                Text(sourceMode == .current ? tr("保留独立快照直到上传成功或移除任务。需要额外空间，保持应用运行。") : tr("使用届时的源文件。请保留原件并保持应用运行，休眠或断网时顺延到下次可用。")).font(Workbench.note).foregroundStyle(Workbench.stone)
                HStack {
                    Button(tr("取消")) { scheduling = false }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button(tr("选择文件…")) { scheduling = false; pickUploads(at: scheduledAt) }
                        .keyboardShortcut(.defaultAction).disabled(scheduledAt <= Date())
                }
            }.frame(width: 360).padding(20)
        }
        .alert(tr("释放本地副本？"), isPresented: Binding(get: { browser.evict != nil }, set: { if !$0 { browser.evict = nil } }), presenting: browser.evict) { entry in
            Button(tr("取消"), role: .cancel) {}
            Button(tr("释放"), role: .destructive) { cache.perform(.evict, entry: entry, model: model, workspace: workspace) }
        } message: { entry in Text(tr("将移除“\(entry.name)”的本地副本。云端文件会保留。")) }
        .onReceive(workspace.$entries) { browser.updateRows($0) }
        .onChange(of: browser.filter) { _, _ in browser.updateRows(workspace.entries) }
        .onChange(of: browser.sortOrder) { _, _ in browser.updateRows(workspace.entries) }
        .onChange(of: workspace.breadcrumbs.last?.id) { _, _ in
            browser.filter = ""
            browser.selectedID = nil
        }
        .sheet(isPresented: $browser.showingAccountCapacity) {
            AccountCapacitySheet(workspace: workspace, close: { browser.showingAccountCapacity = false })
                .buttonStyle(MochiButtonStyle())
        }
        .sheet(isPresented: $browser.isCreatingFolder) { folderSheet.buttonStyle(MochiButtonStyle()) }
        .sheet(item: $browser.info) { entry in informationSheet(entry).buttonStyle(MochiButtonStyle()) }
        .alert(tr("上传后回读文件核对内容？"), isPresented: Binding(
            get: { !browser.pendingFiles.isEmpty }, set: { if !$0 { browser.pendingFiles = [] } }),
            presenting: browser.pendingFiles) { files in
            Button(tr("取消"), role: .cancel) {}
            Button(tr("上传并校验")) {
                guard canWrite, browser.intendedAccount == model.savedConnectionID,
                      browser.intendedDirectory == workspace.breadcrumbs.last?.url else { return }
                workspace.upload(files)
            }
        } message: { files in
            Text(tr("访达位置暂不可用，无法读取目录保护规则。这 \(files.count) 个文件提交后会完整下载一次，核对 SHA-256。请留意下载流量。"))
        }
        .alert(tr("在访达中定位“\(browser.pendingDelete?.name ?? "")”？"),
               isPresented: Binding(get: { browser.pendingDelete != nil },
                                    set: { if !$0 { browser.pendingDelete = nil } }),
               presenting: browser.pendingDelete) { entry in
            Button(tr("取消"), role: .cancel) {}
            Button(tr("在访达中定位")) { workspace.revealForDeletion(entry) }
        } message: { entry in
            Text(browser.deletionNotice + tr("\n这里只打开访达。核对项目后按 ⌘⌫ 删除，操作会影响所有设备。"))
        }
    }

    private var browserContent: some View {
        GeometryReader { geometry in
            let inspectorVisible = browser.inspectorOverride ?? (geometry.size.width >= 860)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 9) {
                    Button {
                        let crumbs = workspace.breadcrumbs
                        if crumbs.count > 1 { workspace.go(to: crumbs[crumbs.count - 2]) }
                    } label: { Image(systemName: "chevron.left") }
                    .mochiSecondaryControl().disabled(workspace.breadcrumbs.count < 2 || workspace.busy)
                    .accessibilityLabel(tr("上一级目录")).help(tr("上一级目录"))
                    breadcrumbs
                    if workspace.isListing { ProgressView().controlSize(.small) }
                    Spacer(minLength: 4)
                    Button(action: chooseUploads) { Label(tr("上传"), systemImage: "arrow.up") }
                        .disabled(!canWrite).help(tr("上传到当前目录。同名文件会被拒绝。"))
                    Button {
                        browser.folderName = ""
                        browser.isCreatingFolder = true
                    } label: { Image(systemName: "folder.badge.plus") }
                    .mochiSecondaryControl().disabled(!canWrite).accessibilityLabel(tr("新建文件夹")).help(tr("新建文件夹"))
                    Menu {
                        Button(tr("定时上传…")) {
                            scheduledAt = Date().addingTimeInterval(3600)
                            scheduling = true
                        }.disabled(!canWrite)
                        Divider()
                        if let selected { fileCommands(selected) }
                        else { Text(tr("请先选择文件或文件夹")) }
                    } label: {
                        Image(systemName: "ellipsis").frame(width: 23, height: 24)
                            .mochiGlassSurface(interactive: true)
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help(tr("所选项目的操作")).accessibilityLabel(tr("文件操作"))
                    filterField
                    Button { workspace.refresh() } label: { Image(systemName: "arrow.clockwise") }
                        .mochiSecondaryControl().disabled(workspace.busy).help(tr("刷新目录")).accessibilityLabel(tr("刷新目录")).keyboardShortcut("r")
                    Button { browser.inspectorOverride = !inspectorVisible } label: {
                        Image(systemName: inspectorVisible ? "sidebar.right" : "rectangle")
                    }.mochiSecondaryControl().help(tr("显示或隐藏检查器")).accessibilityLabel(tr("显示或隐藏检查器"))
                }
                .mochiListToolbar()
                Divider().mochiTrayEdge()
                HSplitView {
                    VStack(alignment: .leading, spacing: 0) {
                        ZStack {
                            table
                            if browser.rows.isEmpty { emptyDirectory }
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                        .overlay {
                            if browser.dropTarget && canWrite {
                                RoundedRectangle(cornerRadius: 6).strokeBorder(Workbench.accent, style: StrokeStyle(lineWidth: 2, dash: [5, 3]))
                                    .padding(3).allowsHitTesting(false).accessibilityHidden(true)
                            }
                        }
                        .dropDestination(for: URL.self) { urls, _ in
                            let files = urls.filter(\.isFileURL)
                            guard canWrite, !files.isEmpty else { return false }
                            if model.nativeFinderEnabled { workspace.upload(files) }
                            else {
                                browser.intendedAccount = model.savedConnectionID
                                browser.intendedDirectory = workspace.breadcrumbs.last?.url
                                browser.pendingFiles = files
                            }
                            return true
                        } isTargeted: { browser.dropTarget = $0 }
                    }
                    .frame(minWidth: 300)
                    if inspectorVisible {
                        inspector.frame(minWidth: 165, idealWidth: 200, maxWidth: 250)
                            .background(Workbench.background)
                    }
                }
                if !workspace.listingMessage.isEmpty {
                    Divider().mochiTrayEdge()
                    Label(workspace.listingMessage, systemImage: "info.circle").font(.callout).textSelection(.enabled)
                        .padding(.horizontal, 12).padding(.vertical, 7)
                }
                CacheOperationBar(cache: cache, workspace: workspace)
                Divider().mochiTrayEdge()
                HStack(spacing: 8) {
                    if workspace.listingConfirmed {
                        Text(browser.filter.isEmpty ? tr("\(workspace.entries.count) 个项目") : tr("匹配 \(browser.rows.count) 项，共 \(workspace.entries.count) 项"))
                    } else {
                        Text(workspace.isListing ? tr("正在读取目录…") : tr("目录未核实"))
                    }
                    if model.savedReadOnly { Label(tr("只读"), systemImage: "lock") }
                    Spacer()
                    Button(action: showTransfers) { Label(tr("传输队列"), systemImage: "arrow.up.arrow.down") }.mochiSecondaryControl().controlSize(.small)
                }.font(Workbench.meta).foregroundStyle(.secondary).padding(.horizontal, 18).padding(.vertical, 7)
            }
            .mochiCollectionTray()
        }
    }

    @ViewBuilder private func fileCommands(_ entry: CloudRemoteEntry) -> some View {
        if entry.isDirectory {
            Button(tr("打开文件夹")) { workspace.enter(entry) }.disabled(workspace.busy)
        } else {
            Button(tr("打开应用副本")) { cache.perform(.open, entry: entry.remote, model: model, workspace: workspace) }.disabled(cache.workingURL != nil)
            let status = cache.status(for: entry.remote)
            Button(status?.isPinned == true ? tr("取消应用长期保留") : tr("保留到应用离线库")) {
                cache.perform(status?.isPinned == true ? .unpin : .pin, entry: entry.remote, model: model, workspace: workspace)
            }.disabled(cache.workingURL != nil)
            if status != nil {
                Button(tr("释放应用缓存…")) { browser.evict = entry.remote }.disabled(cache.workingURL != nil)
            }
        }
        Button(tr("显示简介")) { browser.info = entry }
        Divider()
        Button(tr("前往访达删除…")) {
            browser.checkingDeletion = true
            Task {
                defer { browser.checkingDeletion = false }
                if let notice = await workspace.prepareFinderDeletion(entry) {
                    browser.deletionNotice = notice
                    browser.pendingDelete = entry
                }
            }
        }.disabled(!canWrite || browser.checkingDeletion)
    }

    private var inspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                WorkbenchHeading(text: selected == nil ? tr("目录信息") : tr("项目简介"))
                if let entry = selected {
                    VStack(spacing: 5) {
                        FileGlyph(name: entry.name, directory: entry.isDirectory, side: 54)
                            .padding(.bottom, 3)
                        Text(entry.name).font(.headline).textSelection(.enabled).multilineTextAlignment(.center).lineLimit(3)
                        Text(entry.isDirectory ? tr("文件夹") : entry.name.components(separatedBy: ".").count > 1
                             ? tr("\((entry.name as NSString).pathExtension.uppercased()) 文件") : tr("文件"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 8)
                    Divider()
                    WorkbenchDatum(title: tr("大小"), value: WorkspaceFormat.bytes(entry.isDirectory ? nil : entry.size))
                    WorkbenchDatum(title: tr("修改时间"), value: WorkspaceFormat.date(entry.modified))
                    WorkbenchDatum(title: tr("创建时间"), value: WorkspaceFormat.date(entry.created))
                    if !entry.isDirectory {
                        Divider()
                        let stored = cache.status(for: entry.remote)
                        WorkbenchDatum(title: tr("MochiMount 本地副本"), value: stored.map { $0.isPinned ? tr("长期保留") : tr("临时缓存") } ?? tr("应用尚未缓存"))
                        Button(tr("打开应用副本")) { cache.perform(.open, entry: entry.remote, model: model, workspace: workspace) }.disabled(cache.workingURL != nil)
                        Button(stored?.isPinned == true ? tr("取消应用长期保留") : tr("保留到应用离线库")) {
                            cache.perform(stored?.isPinned == true ? .unpin : .pin, entry: entry.remote, model: model, workspace: workspace)
                        }.disabled(cache.workingURL != nil)
                    }
                } else {
                    HStack(spacing: 8) {
                        FileGlyph(name: "", directory: true, side: 39)
                        Text(workspace.breadcrumbs.last?.name ?? tr("授权目录")).font(.headline).lineLimit(2)
                    }
                    Divider()
                    WorkbenchDatum(title: tr("服务器"), value: URL(string: model.savedEndpoint)?.host ?? "—")
                    WorkbenchDatum(title: tr("访问协议"), value: "WebDAV")
                    WorkbenchDatum(title: tr("项目"), value: tr("\(workspace.entries.count) 个"))
                }
                Divider()
                WorkbenchHeading(text: tr("存储空间"))
                if let checked = workspace.lastQuota {
                    Text(tr("WebDAV · ") + checked.formatted(date: .abbreviated, time: .shortened))
                        .font(Workbench.meta).foregroundStyle(Workbench.stone)
                }
                if workspace.usedBytes == nil && workspace.availableBytes == nil {
                    Text(tr("服务端未提供容量")).font(.callout).foregroundStyle(.secondary)
                } else {
                    if let total = totalQuota, total > 0, let used = workspace.usedBytes {
                        ProgressView(value: min(1, Double(used) / Double(total))).progressViewStyle(.linear)
                    }
                    WorkbenchDatum(title: tr("已用 / 总计"), value: WorkspaceFormat.bytes(workspace.usedBytes) + " / " + WorkspaceFormat.bytes(totalQuota))
                    WorkbenchDatum(title: tr("可用"), value: WorkspaceFormat.bytes(workspace.availableBytes))
                }
                Button(tr("查询 123 账号容量…")) { browser.showingAccountCapacity = true }.mochiSecondaryControl().controlSize(.small)
            }.padding(.horizontal, 15).padding(.vertical, 14).frame(maxWidth: .infinity, alignment: .leading)
        }.frame(maxHeight: .infinity)
    }

    private var filterField: some View {
        CollectionSearchField(title: tr("筛选文件"), accessibilityTitle: tr("按名称筛选当前目录"), text: $browser.filter)
            .frame(minWidth: 84, idealWidth: 108, maxWidth: 130)
    }

    private var breadcrumbs: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    Image(systemName: "externaldrive.connected.to.line.below").foregroundStyle(Workbench.accent)
                    if workspace.breadcrumbs.isEmpty {
                        Text(tr("授权目录")).font(.callout.weight(.medium))
                    }
                    ForEach(workspace.breadcrumbs) { crumb in
                        HStack(spacing: 6) {
                            if crumb.id != workspace.breadcrumbs.first?.id {
                                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
                            }
                            if crumb.id == workspace.breadcrumbs.last?.id {
                                Text(crumb.name).font(.callout.weight(.semibold))
                            } else {
                                Button(crumb.name) { workspace.go(to: crumb) }
                                    .controlSize(.small).disabled(workspace.busy)
                            }
                        }.id(crumb.id)
                    }
                }
            }
            .scrollIndicators(.hidden)
            .onChange(of: workspace.breadcrumbs.last?.id, initial: true) { _, id in
                if let id { proxy.scrollTo(id, anchor: .trailing) }
            }
        }
    }

    private var table: some View {
        Table(browser.rows, selection: $browser.selectedID, sortOrder: $browser.sortOrder) {
            TableColumn(tr("名称"), value: \.name) { entry in
                HStack(spacing: 7) {
                    FileGlyph(name: entry.name, directory: entry.isDirectory, side: 21)
                    Text(entry.name).lineLimit(1).truncationMode(.middle)
                    if let status = cache.status(for: entry.remote) {
                        Image(systemName: status.isPinned ? "pin.fill" : "checkmark.circle")
                            .font(.caption2).foregroundStyle(Workbench.accent)
                            .help(status.isPinned ? tr("应用离线库长期保留") : tr("已有应用临时副本"))
                    }
                }.padding(.vertical, 2).help(entry.name)
            }
            .width(min: 104, ideal: 222)
            TableColumn(tr("大小"), value: \.sortSize) { entry in
                Text(WorkspaceFormat.bytes(entry.isDirectory ? nil : entry.size))
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 49, ideal: 67)
            TableColumn(tr("修改时间"), value: \.sortModified) { entry in
                Text(WorkspaceFormat.tableDate(entry.modified)).lineLimit(1).foregroundStyle(.secondary).help(WorkspaceFormat.date(entry.modified))
            }
            .width(min: 77, ideal: 99)
            TableColumn(tr("创建时间"), value: \.sortCreated) { entry in
                Text(WorkspaceFormat.tableDate(entry.created)).lineLimit(1).foregroundStyle(.secondary).help(WorkspaceFormat.date(entry.created))
            }
            .width(min: 77, ideal: 99)
        }
        .contextMenu(forSelectionType: CloudRemoteEntry.ID.self) { ids in
            if let id = ids.first, let entry = workspace.entries.first(where: { $0.id == id }) {
                fileCommands(entry)
            }
        } primaryAction: { ids in
            guard !workspace.busy, let id = ids.first, let entry = workspace.entries.first(where: { $0.id == id }) else { return }
            if entry.isDirectory { workspace.enter(entry) }
            else { cache.perform(.open, entry: entry.remote, model: model, workspace: workspace) }
        }
        .environment(\.defaultMinListRowHeight, 29)
        .alternatingRowBackgrounds(.disabled)
        .scrollContentBackground(.hidden)
        .frame(minHeight: 140)
        .accessibilityLabel(tr("云端文件列表"))
    }

    @ViewBuilder private var emptyDirectory: some View {
        if workspace.isListing {
            ProgressView(tr("正在读取目录…")).padding(.top)
        } else if !workspace.listingConfirmed {
            WorkspacePlaceholder(symbol: "folder.badge.questionmark", title: tr("暂时无法确认目录内容"), detail: tr("请重新读取，避免重复上传。")) {
                Button(tr("重新读取")) { workspace.refresh() }.disabled(workspace.busy)
            }
        } else if !browser.filter.isEmpty {
            WorkspacePlaceholder(symbol: "magnifyingglass", title: tr("没有匹配的项目"), detail: tr("试试其他文件名。")) {
                Button(tr("清除筛选")) { browser.filter = "" }.mochiSecondaryControl()
            }
        } else {
            WorkspacePlaceholder(symbol: "folder", title: tr("此目录为空"), detail: model.savedReadOnly ? tr("此目录中没有可浏览的项目。") : tr("在这里新建文件夹，或从访达拖入文件上传。")) { EmptyView() }
        }
    }

    private var totalQuota: Int64? {
        guard let used = workspace.usedBytes, let available = workspace.availableBytes else { return nil }
        let (sum, overflow) = used.addingReportingOverflow(available)
        return overflow ? nil : sum
    }

    private func chooseUploads() { pickUploads(at: nil) }
    private func pickUploads(at date: Date?) {
        let account = model.savedConnectionID
        let directory = workspace.breadcrumbs.last?.url
        let panel = NSOpenPanel()
        panel.title = tr("选择要上传的文件")
        panel.message = model.nativeFinderEnabled ? tr("开启增强校验的目录会回读上传内容，额外消耗同等下载流量。") : tr("访达未启用，将回读上传的文件核对内容，额外消耗同等下载流量。")
        panel.prompt = date == nil ? tr("上传") : tr("加入定时队列")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK, canWrite, model.savedConnectionID == account, workspace.breadcrumbs.last?.url == directory {
            if let date, sourceMode == .current { workspace.freezeUploads(panel.urls, at: date) }
            else { workspace.upload(panel.urls, notBefore: date) }
            if date != nil { showTransfers() }
        }
    }

    private var folderSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(tr("新建云端文件夹"), systemImage: "folder.badge.plus").font(.title3.weight(.semibold))
            TextField(tr("文件夹名称"), text: $browser.folderName).textFieldStyle(.roundedBorder)
                .controlSize(.large).accessibilityLabel(tr("文件夹名称"))
            HStack {
                Spacer()
                Button(tr("取消")) { browser.isCreatingFolder = false }.keyboardShortcut(.cancelAction)
                Button(tr("创建")) {
                    browser.isCreatingFolder = false
                    workspace.createDirectory(browser.folderName)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canWrite || browser.folderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(20).frame(width: 354).background(Workbench.background)
    }

    private func informationSheet(_ entry: CloudRemoteEntry) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: entry.isDirectory ? "folder.fill" : "doc.fill").font(.title2).foregroundStyle(Workbench.accent)
                Text(entry.name).font(.headline).textSelection(.enabled).lineLimit(3)
            }
            Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 8) {
                infoRow(tr("种类"), value: entry.isDirectory ? tr("文件夹") : tr("文件"))
                infoRow(tr("大小"), value: entry.isDirectory ? "—" : entry.size.map { tr("\(WorkspaceFormat.bytes($0))（\($0.formatted()) 字节）") } ?? "—")
                infoRow(tr("创建时间"), value: entry.created?.formatted(date: .complete, time: .standard) ?? "—")
                infoRow(tr("修改时间"), value: entry.modified?.formatted(date: .complete, time: .standard) ?? "—")
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(13).mochiPaper()
            HStack { Spacer(); Button(tr("完成")) { browser.info = nil }.keyboardShortcut(.defaultAction) }
        }.padding(20).frame(minWidth: 350, maxWidth: 440).background(Workbench.background)
    }

    private func infoRow(_ label: String, value: String) -> some View {
        GridRow { Text(label).foregroundStyle(.secondary); Text(value).textSelection(.enabled) }
    }
}

@MainActor
private final class CapacityDraft: ObservableObject {
    @Published var token = ""
}

@MainActor
private struct AccountCapacitySheet: View {
    @ObservedObject var workspace: WorkspaceModel
    let close: () -> Void
    @StateObject private var draft = CapacityDraft()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(tr("查询 123 账号容量"), systemImage: "externaldrive").font(.title3.weight(.semibold))
            VStack(alignment: .leading, spacing: 11) {
                Text(tr("此查询需要 123 开放平台单独签发的 access token。WebDAV 应用密码用于云盘连接。"))
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                SecureField(tr("开放平台 access token"), text: $draft.token)
                    .textFieldStyle(.roundedBorder).controlSize(.large)
                Label(tr("令牌仅用于本次请求，查询结果保留到本次会话结束。"), systemImage: "lock")
                    .font(.caption).foregroundStyle(.secondary)
                if !workspace.openCapacitySummary.isEmpty {
                    Text(workspace.openCapacitySummary).font(.callout).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(14).mochiPaper()
            HStack {
                if workspace.openCapacityBusy { ProgressView().controlSize(.small).accessibilityLabel(tr("正在查询")) }
                Spacer()
                Button(tr("关闭")) { draft.token = ""; close() }.mochiSecondaryControl().keyboardShortcut(.cancelAction)
                Button(tr("查询容量")) {
                    let token = draft.token
                    draft.token = ""
                    workspace.check123Capacity(token: token)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(workspace.openCapacityBusy || draft.token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(20).frame(width: 424).background(Workbench.background)
    }
}

struct WorkspacePlaceholder<Action: View>: View {
    let symbol: String
    let title: String
    let detail: String
    var isSuccess = false
    var animateSuccess = true
    @ViewBuilder let action: () -> Action
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var showsSuccess = false

    var body: some View {
        VStack(spacing: 9) {
            ZStack {
                Circle().fill(Workbench.background)
                    .overlay { Circle().strokeBorder(Workbench.border, lineWidth: 1) }
                if isSuccess {
                    Circle().inset(by: 4).fill(Workbench.verified.opacity(0.10))
                        .scaleEffect(showsSuccess || reduceMotion || !animateSuccess ? 1 : 0.75)
                        .opacity(showsSuccess || reduceMotion || !animateSuccess ? 1 : 0)
                }
                if !isSuccess || reduceMotion || !animateSuccess { glyph }
                else if showsSuccess {
                    if #available(macOS 26.0, *) {
                        glyph.transition(.symbolEffect(.drawOn, options: .speed(0.9)))
                    } else {
                        glyph.transition(.scale(scale: 0.8).combined(with: .opacity))
                    }
                }
            }
            .frame(width: isSuccess ? 62 : 54, height: isSuccess ? 62 : 54)
            .padding(.bottom, 3)
            .accessibilityHidden(true)

            Text(title).font(.headline)
            if !detail.isEmpty {
                Text(detail).font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
            action()
        }
        .padding(20)
        .task {
            guard isSuccess, animateSuccess, !reduceMotion else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            withAnimation(.smooth(duration: 0.48)) { showsSuccess = true }
        }
    }

    private var glyph: some View {
        Image(systemName: symbol)
            .font(.system(size: isSuccess ? 31 : 24, weight: isSuccess ? .regular : .medium))
            .foregroundStyle(isSuccess ? Workbench.verified : Workbench.accent)
    }
}
