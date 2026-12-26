import AppKit
import SwiftUI

struct CloudEvent: Identifiable, Equatable, Sendable {
    enum Level: Equatable, Sendable { case info, success, warning, error }
    enum Scope: Equatable, Sendable { case action, connection, finder }
    let id = UUID()
    let date: Date
    let title: String
    let detail: String
    let level: Level
    let scope: Scope
    var resolvedAt: Date?

    init(_ title: String, detail: String = "", level: Level = .info, date: Date = Date(), scope: Scope = .action) {
        self.title = title
        self.detail = detail
        self.level = level
        self.date = date
        self.scope = scope
    }
}

private enum CloudPage: String, Identifiable {
    case trash, files, offline, transfers, issues, storage, overview, connection, advanced, diagnostics, backup, organize
    var id: Self { self }
    var name: String {
        switch self {
        case .backup: tr("自动备份")
        case .organize: tr("整理与历史")
        case .files: tr("应用文件浏览器")
        case .offline: tr("应用离线库")
        case .transfers: tr("传输队列")
        case .trash: tr("最近删除")
        case .issues: tr("同步问题")
        case .storage: tr("本机存储")
        case .overview: tr("我的云盘")
        case .connection: tr("连接管理")
        case .advanced: tr("偏好设置")
        case .diagnostics: tr("诊断记录")
        }
    }
    var symbol: String {
        switch self {
        case .backup: "arrow.triangle.2.circlepath"
        case .organize: "square.stack.3d.up"
        case .files: "folder"
        case .offline: "internaldrive"
        case .transfers: "arrow.up.arrow.down"
        case .trash: "trash"
        case .issues: "exclamationmark.bubble"
        case .storage: "externaldrive"
        case .overview: "externaldrive.fill"
        case .connection: "network"
        case .advanced: "switch.2"
        case .diagnostics: "waveform.path.ecg"
        }
    }
}

// The AppKit-backed List and segmented Picker can write selection while
// reconciling a view update. Keep this window's state in SwiftUI's transaction
// rather than publishing objectWillChange synchronously from those callbacks.
private struct CloudViewState {
    var page = CloudPage.overview
    var revealPassword = false
    var confirmForget = false
    var confirmDisableFinder = false
    var disableAccount: String?
    var showBusyWarning = false
    var confirmReadOnly = false
    var justCopied = false
    var settingsFilter = ""
    var settingsScope = 1
    var openVersions = false

    var sidebarSelection: CloudPage? {
        get { page }
        set {
            // A transient deselection must not reset the open detail page.
            if let newValue { page = newValue }
        }
    }
}

@MainActor struct CloudRootView: View {
    @ObservedObject var model: CloudModel
    @ObservedObject var workspace: WorkspaceModel
    @ViewState private var navigation = CloudViewState()
    @ObservedObject private var cache: CacheShelf
    @ObservedObject private var policy = NetworkPolicy.shared
    @AppStorage(LoginWindowPreference.key) private var hideMainWindowAtLogin = LoginWindowPreference.defaultValue
    @AppStorage("mm.queue.small") private var smallFirst = false
    @AppStorage("mm.queue.night") private var largeAtNight = false
    @AppStorage("mm.queue.cap") private var dailyLimit = 0
    @Environment(\.controlActiveState) private var activeState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: CloudModel, workspace: WorkspaceModel) {
        self.model = model
        self.workspace = workspace
        self.cache = workspace.cache
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 176, ideal: sidebarWidth, max: 260)
        } detail: {
            GeometryReader { bounds in
                detail
                    .frame(width: bounds.size.width, height: bounds.size.height, alignment: .topLeading)
            }
                .buttonStyle(MochiButtonStyle())
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Workbench.background)
                .navigationTitle(navigation.page.name)
                .toolbarBackground(Workbench.background, for: .windowToolbar)
                .toolbarBackground(.visible, for: .windowToolbar)
                .toolbar {
                    if model.isConfigured {
                        ToolbarItem(placement: .automatic) {
                            Button { SearchWindow.show(model) } label: { Image(systemName:"magnifyingglass") }
                                .buttonStyle(.automatic).help(tr("搜索云盘 ⇧⌘F")).accessibilityLabel(tr("搜索云盘"))
                        }
                    }
                    if model.isConfigured {
                        ToolbarItem(placement: .primaryAction) {
                            FinderEntryControl(model: model).buttonStyle(.automatic)
                        }
                        if #available(macOS 26.0, *) {
                            ToolbarSpacer(.fixed, placement: .primaryAction)
                        }
                    }
                }
        }
        .navigationSplitViewStyle(.balanced)
        .mochiScrollEdge()
        .frame(minWidth: 850, minHeight: 560)
        .onAppear {
            handleNavigation(model.pendingPage)
        }
        .onChange(of: model.pendingPage) { _, value in handleNavigation(value) }
        .onChange(of: navigation.page) { _, page in
            navigation.revealPassword = false
            if page != .advanced { navigation.settingsFilter = "" }
        }
        .onChange(of: model.savedConnectionID) { _, _ in
            if !model.isConfigured { navigation.page = .overview }
        }
        .onChange(of: activeState) { _, state in
            if state == .key && navigation.page == .advanced {
                model.refreshLoginItem()
                workspace.refreshNotificationStatus()
            }
        }
        .alert(tr("停用访达位置？"), isPresented: $navigation.confirmDisableFinder) {
            Button(tr("取消"), role: .cancel) {}
            Button(tr("停用位置"), role: .destructive) {
                if let account = navigation.disableAccount { model.unmount(account: account) }
            }
        } message: { Text(tr("macOS 将从访达移除“123云盘”。请先完成正在进行的文件传输。")) }
        .alert(tr("还有工作未完成"), isPresented: $navigation.showBusyWarning) {
            Button(tr("查看传输队列")) { navigation.page = .transfers }
            Button(tr("取消"), role: .cancel) {}
        } message: {
            Text(tr("请等文件传输、校验或备份完成后再操作。访达位置和已保存的连接保持不变。"))
        }
        .alert(tr("移除已保存的连接？"), isPresented: $navigation.confirmForget) {
            Button(tr("取消"), role: .cancel) {}
            Button(tr("移除连接"), role: .destructive) { model.forgetConnection() }
        } message: { Text(tr("MochiMount 将移除本机保存的账号和钥匙串凭证。云盘文件会保留。")) }
        .alert(model.readOnly ? tr("允许写入云盘？") : tr("切换为只读模式？"), isPresented: $navigation.confirmReadOnly) {
            Button(tr("取消"), role: .cancel) {}
            Button(model.readOnly ? tr("允许写入") : tr("切换为只读")) {
                model.changeSetting(\.readOnly, to: !model.readOnly)
            }
        } message: {
            Text(model.readOnly
                 ? tr("应用将按 123 云盘授权范围允许上传、改名和删除。下次启用访达位置时同步应用。")
                 : tr("应用将限制上传、改名和删除。下次启用访达位置时同步应用。"))
        }
        .alert(tr("偏好设置未保存"), isPresented: Binding(get: { model.settingsFailure != nil },
                                                set: { if !$0 { model.dismissSettingsFailure() } })) {
            Button(tr("好"), role: .cancel) {}
        } message: { Text(tr("已恢复原来的选项。\(model.settingsFailure ?? "")")) }
    }

    @ViewBuilder private var detail: some View {
        switch navigation.page {
        case .backup:
            BackupPane(workspace: workspace).id(model.savedConnectionID)
        case .organize:
            TidyPane(cloud: model, workspace: workspace).id(model.savedConnectionID)
        case .files:
            RemoteFilesPane(model: model, workspace: workspace, cache: cache,
                            configure: { navigation.page = .connection },
                            showTransfers: { navigation.page = .transfers })
        case .offline:
            OfflineFilesPane(model: model, workspace: workspace, cache: cache, configure: { navigation.page = .connection },
                             showUploadChecks: showUploadChecks)
        case .transfers:
            TransfersPane(workspace: workspace, readOnly: model.savedReadOnly, showFiles: { navigation.page = .files })
        case .trash:
            FinderTrashPane(model: model, openVersions: navigation.openVersions).onDisappear { navigation.openVersions = false }.id(String(model.nativeFinderEnabled) + (model.savedConnectionID ?? ""))
        case .issues:
            SyncIssuesPane(workspace: workspace, isConfigured: model.isConfigured,
                           openConnection: { navigation.page = .connection }, openProtection: { navigation.page = .trash })
        case .storage:
            CacheUsagePane(workspace: workspace, account: model.savedConnectionID, finderEnabled: model.nativeFinderEnabled,
                           openSettings: {
                               navigation.settingsScope = 2
                               navigation.settingsFilter = ""
                               navigation.page = .advanced
                           }, openConnection: { navigation.page = .connection },
                           openTransfer: showTransfer)
        case .overview:
            MochiVolumeHome(model: model, workspace: workspace,
                            openConnection: { navigation.page = .connection },
                            openTransfers: { navigation.page = .transfers },
                            openTransfer: showTransfer,
                            openStorage: { navigation.page = .storage },
                            openIssues: { navigation.page = .issues },
                            openSettings: { navigation.page = .advanced },
                            requestDisable: {
                                guard !workspace.hasWorkPreventingDetach else { navigation.showBusyWarning = true; return }
                                navigation.disableAccount = model.savedConnectionID
                                navigation.confirmDisableFinder = true
                            })
        default:
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    switch navigation.page {
                    case .connection: connection
                    case .advanced: advanced
                    case .diagnostics: diagnostics
                    default: EmptyView()
                    }
                }
                .frame(maxWidth: 740, alignment: .leading)
                .padding(.horizontal, 24).padding(.vertical, 20)
                .frame(maxWidth: .infinity)
            }
            .id(navigation.page)
            .mochiScrollEdge()
        }
    }

    private func handleNavigation(_ raw: String?) {
        guard let raw else { return }
        if raw == "home" { navigation.page = .overview }
        else if raw == "versions" { navigation.openVersions = true; navigation.page = .trash }
        else if raw == "cache" { navigation.page = .offline }
        else if let page = CloudPage(rawValue: raw) { navigation.page = page }
        model.pendingPage = nil
    }

    private func showTransfer(_ id: UUID) {
        workspace.requestedTransferID = id
        navigation.page = .transfers
    }

    private func showUploadChecks() {
        if let completed = workspace.jobs.first(where: { $0.canCheckUpload }) { showTransfer(completed.id) }
        else { navigation.page = .transfers }
    }

    private var sidebarWidth: CGFloat {
        let pages: [CloudPage] = [.overview, .transfers, .issues, .storage, .trash, .connection, .advanced]
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        let labels = pages.map { ($0.name as NSString).size(withAttributes: [.font: font]).width }
        return min(234, max(190, ceil(labels.max() ?? 0) + 78))
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                CloudBrandMark(side: 34)
                Text(verbatim: "MochiMount")
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                    .tracking(-0.65)
            }
            .foregroundStyle(Workbench.ink)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.horizontal, 9).padding(.top, 4).padding(.bottom, 8)
            List(selection: $navigation.sidebarSelection) {
                Section {
                    sidebarItem(.overview)
                    sidebarItem(.transfers)
                    sidebarItem(.issues)
                    sidebarItem(.storage)
                    sidebarItem(.trash)
                } header: { sidebarHeading(tr("工作区")) }
                Section {
                    sidebarItem(.connection)
                    sidebarItem(.advanced)
                } header: { sidebarHeading(tr("管理")) }
            }
            .listStyle(.sidebar)
            .transaction { $0.animation = nil }
            .environment(\.defaultMinListRowHeight, 30)
            .scrollContentBackground(.hidden)
            .tint(Workbench.accent)
            Divider().mochiTrayEdge().padding(.horizontal, 13)
            connectionIndicator
        }
        .background { MochiBinder().ignoresSafeArea(.container, edges: .top) }
        .accessibilityElement(children: .contain).accessibilityLabel(tr("工作区导航"))
    }

    private var connectionIndicator: some View {
        let health = model.connectionHealth
        let configured = model.isConfigured
        let title = configured ? (health == .idle ? tr("已保存连接") : health.title) : tr("尚未设置连接")
        let destination: CloudPage = !configured || model.authorizationFailureDate != nil ? .connection : .diagnostics
        let light: Color = switch health {
        case .healthy: Workbench.verified
        case .offline, .recovering, .needsAttention: Workbench.warning
        case .checking: .blue
        case .idle: Workbench.stone
        }
        return Button { navigation.page = destination } label: {
            HStack(spacing: 8) {
                Circle().fill(light)
                    .frame(width: 7, height: 7).padding(2)
                    .overlay { Circle().strokeBorder(Workbench.border) }
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(Workbench.note.weight(.semibold)).foregroundStyle(Workbench.ink)
                    if configured {
                        Text(model.finderNeedsRepair ? tr("访达位置未就绪") : workspace.finderStatusStale ? tr("访达进度待更新") : model.nativeFinderEnabled ? tr("访达位置已启用") :
                                model.nativeFinderRegistered ? tr("等待访达授权") : tr("访达位置未启用"))
                            .font(Workbench.meta).foregroundStyle(Workbench.stone)
                    }
                }
                Spacer(minLength: 2)
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(Workbench.stone)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14).frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(destination == .connection ? tr("打开连接管理") : tr("查看连接诊断"))
    }

    private func sidebarHeading(_ title: String) -> some View {
        Text(title).font(Workbench.meta.weight(.semibold)).foregroundStyle(Workbench.stone)
    }

    private func sidebarItem(_ page: CloudPage) -> some View {
        let selected = navigation.page == page
        // Let the system match the foreground to the actual row emphasis.
        // A key window can contain an unfocused, pale inactive sidebar.
        return Label {
            let text = Text(page.name).font(.body.weight(selected ? .semibold : .regular))
            Group {
                if selected && activeState == .key { text }
                else { text.foregroundStyle(Workbench.ink) }
            }.lineLimit(1).minimumScaleFactor(0.82).help(page.name)
        } icon: {
            Group {
                if selected && activeState == .key { Image(systemName: page.symbol) }
                else { Image(systemName: page.symbol).foregroundStyle(Workbench.stone) }
            }
        }
        .accessibilityLabel(Text(page.name))
        .badge(page == .transfers ? workspace.activeTransferCount : (page == .issues ? workspace.activeIssueCount : 0))
        .tag(page)
    }

    private var canUseSavedProfile: Bool {
        guard let url = try? ConnectionProfile.validatedEndpoint(model.endpoint) else { return false }
        return model.savedProfile?.matches(endpoint: url, username: model.username.trimmingCharacters(in: .whitespacesAndNewlines)) == true &&
            model.password.isEmpty
    }

    private func connectionStep(_ name: String, number: Int, done: Bool, active: Bool) -> some View {
        HStack(spacing: 7) {
            if done {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 17)).foregroundStyle(Workbench.verified)
            } else {
                Text(verbatim: String(number)).font(Workbench.meta.weight(.semibold).monospacedDigit())
                    .frame(width: 19, height: 19)
                    .foregroundStyle(active ? Color.white : Workbench.stone)
                    .background(active ? Color.black : Workbench.sand, in: Circle())
            }
            Text(name).font(Workbench.note.weight(active ? .semibold : .regular))
                .foregroundStyle(active ? Workbench.ink : Workbench.stone)
        }
        .accessibilityElement(children: .ignore).accessibilityLabel(name)
        .accessibilityValue(done ? tr("已完成") : active ? tr("当前步骤") : tr("未完成"))
    }

    @ViewBuilder private var connection: some View {
        let authorized = canUseSavedProfile && model.authorizationFailureDate == nil
        let entered = authorized || !model.username.isEmpty && !model.password.isEmpty
        if !model.nativeFinderEnabled || model.authorizationFailureDate != nil {
            HStack(spacing: 12) {
                connectionStep(tr("填写应用密码"), number: 1, done: entered, active: !entered)
                settingRule.frame(maxWidth: 54)
                connectionStep(tr("验证授权目录"), number: 2, done: authorized, active: entered && !authorized)
                settingRule.frame(maxWidth: 54)
                connectionStep(tr("启用访达"), number: 3, done: authorized && model.nativeFinderEnabled,
                               active: authorized && !model.nativeFinderEnabled)
            }.frame(maxWidth: .infinity).padding(.top, 4)
        }
        settingsSection(tr("123云盘 WebDAV"), symbol: "network") {
            field(tr("服务器地址")) {
                TextField("https://webdav.123pan.cn/webdav", text: $model.endpoint)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .accessibilityLabel(tr("WebDAV 服务器地址")).disabled(model.isMounted)
            }
            settingRule
            field(tr("账号"), hint: tr("填写 123 云盘授权页显示的账号。")) {
                TextField(tr("123 云盘账号"), text: $model.username)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel(tr("WebDAV 账号")).disabled(model.isMounted)
            }
            settingRule
            field(tr("应用密码"), hint: model.authorizationFailureDate != nil ? tr("重新输入应用密码即可恢复当前访达位置及待传输项目。") : model.isConfigured ? tr("沿用同一服务器和账号时可留空。") : tr("在 123 云盘网页版打开“工具中心 → 第三方挂载 → 添加应用”，复制生成的应用密码。")) {
                HStack(spacing: 8) {
                    Group {
                        if navigation.revealPassword {
                            TextField(tr("应用密码"), text: $model.password)
                        } else {
                            SecureField(tr("应用密码"), text: $model.password)
                        }
                    }
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel(tr("WebDAV 应用密码"))
                    Button { navigation.revealPassword.toggle() } label: {
                        Image(systemName: navigation.revealPassword ? "eye.slash" : "eye").frame(width: 28, height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).foregroundStyle(Workbench.stone)
                    .help(navigation.revealPassword ? tr("隐藏密码") : tr("显示密码"))
                    .accessibilityLabel(navigation.revealPassword ? tr("隐藏密码") : tr("显示密码"))
                }
            }
            settingRule
            HStack {
                if let portal = URL(string: "https://www.123pan.com/thirdPartyMount/?source_page=tool") {
                    Link(destination: portal) { Label(tr("获取应用密码"), systemImage: "arrow.up.right.square").frame(minHeight: 28) }
                        .buttonStyle(.plain).font(Workbench.note.weight(.medium)).foregroundStyle(Workbench.accent)
                }
                Spacer()
                Button(model.authorizationFailureDate == nil ? tr("测试并保存") : tr("重新验证并连接")) { navigation.revealPassword = false; model.saveAndTest() }
                    .buttonStyle(MochiButtonStyle(paper: authorized && !model.nativeFinderEnabled))
            }
            .padding(.vertical, 12)
        }
        .disabled(model.isBusy || model.nativeFinderBusy)
        if !model.statusMessage.isEmpty { statusLine }
        if model.isConfigured && !model.nativeFinderEnabled && authorized {
            HStack(spacing: 16) {
                Text(model.nativeFinderSummary)
                    .font(Workbench.note).foregroundStyle(Workbench.stone).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                FinderEntryControl(model: model)
            }.padding(16).mochiPaper()
        }
        if model.isMounted {
            Label(tr("可直接更新应用密码。切换账号或服务器前，请先停用访达位置。"), systemImage: "info.circle")
                .font(Workbench.note).foregroundStyle(Workbench.stone)
        }
        HStack {
            Label(tr("凭证保存在 macOS 钥匙串中"), systemImage: "lock")
                .font(Workbench.meta).foregroundStyle(Workbench.stone)
            Spacer()
            if model.isConfigured {
                Button(tr("移除已保存的连接…")) {
                    if workspace.hasWorkPreventingDetach { navigation.showBusyWarning = true }
                    else { navigation.confirmForget = true }
                }
                    .controlSize(.small).mochiSecondaryControl()
                    .disabled(model.isMounted || model.isBusy || model.nativeFinderBusy)
            }
        }
    }

    private func preference<Value: Equatable>(_ key: ReferenceWritableKeyPath<CloudModel, Value>) -> Binding<Value> {
        Binding(get: { model[keyPath: key] }, set: { model.changeSetting(key, to: $0) })
    }

    private var accessHint: String {
        if model.finderNeedsRepair { return tr("请先在诊断记录中检查访达位置，再切换读写模式。") }
        if model.isMounted { return tr("请先在「我的云盘」停用访达位置，再切换读写模式。") }
        if model.canCancelRecovery { return tr("请先停止恢复，再切换读写模式。") }
        return tr("限制访达和应用内的云端写入。关闭后按云盘授权读写。")
    }

    private var settingsGroups: Set<Int> {
        let catalog = [tr("启动与通知 mac 登录 启动 隐藏主窗口 打开 访达位置 开机 自动挂载 同步失败 冲突 通知"),
                       tr("访问与恢复 只读模式 允许写入 网络 自动恢复 中断 断网 检查间隔"),
                       tr("下载与磁盘 临时下载保留时间 缓存 磁盘可用空间阈值 智能 文档 视频 压缩包 高频 常用"),
                       tr("网络与传输 上传 下载 策略 流量 低电量 限速 热点 自动识别 优先 排队 小文件 大文件 夜间 1 GB 队列 每日 阈值"),
                       tr("快捷键与隐私 菜单栏 文件名 隐藏 投屏 快速搜索 组合键"),
                       tr("迁移与索引 导入 导出 设置 备份 保护规则 常用目录 清除 搜索索引"),
                       tr("更多工具 自动备份 整理与历史 应用文件浏览器 应用离线库 诊断记录 整包核对 历史版本")]
        let words = navigation.settingsFilter.split(separator: " ")
        if words.isEmpty {
            switch navigation.settingsScope {
            case 1: return [0, 1]
            case 2: return [2, 3]
            case 3: return [4, 5]
            case 4: return [6]
            default: break
            }
        }
        return Set(catalog.indices.filter { i in words.allSatisfy { catalog[i].localizedStandardContains(String($0)) } })
    }

    @ViewBuilder private var advanced: some View {
        HStack(spacing: 14) {
            scopePicker
            Spacer(minLength: 0)
            settingsSearch.frame(minWidth: 180, maxWidth: 300).layoutPriority(1)
        }
        settingsContent
    }

    private func toolRow(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol).frame(width: 20).foregroundStyle(Workbench.stone)
                Text(title).foregroundStyle(Workbench.ink)
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(Workbench.stone)
            }
            .frame(minHeight: 42).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var scopePicker: some View {
        Picker(tr("设置分组"), selection: $navigation.settingsScope) {
            Text(tr("通用")).tag(1)
            Text(tr("存储与传输")).tag(2)
            Text(tr("隐私与迁移")).tag(3)
            Text(tr("更多工具")).tag(4)
        }.labelsHidden().mochiAdaptivePicker(minimum: 302)
            .disabled(!navigation.settingsFilter.isEmpty)
    }

    private var settingsSearch: some View {
        HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(Workbench.stone)
            TextField(tr("搜索偏好设置"), text: $navigation.settingsFilter).textFieldStyle(.plain)
            if !navigation.settingsFilter.isEmpty {
                Button { navigation.settingsFilter = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(Workbench.stone).accessibilityLabel(tr("清空搜索"))
            }
        }.padding(.horizontal, 12).frame(height: 34).mochiPaper(cornerRadius: 10)
    }

    @ViewBuilder private var settingsContent: some View {
        if settingsGroups.contains(6) {
            settingsSection(tr("更多工具"), symbol: "wrench.and.screwdriver") {
                ForEach([CloudPage.backup, .organize, .files, .offline, .diagnostics]) { page in
                    toolRow(page.name, symbol: page.symbol) { navigation.page = page }
                    settingRule
                }
                toolRow(tr("整包核对"), symbol: "checklist") { DeliveryDesk.show(workspace: workspace) }
                    .disabled(!model.isConfigured)
                settingRule
                toolRow(tr("历史版本"), symbol: "clock.arrow.circlepath") { model.pendingPage = "versions" }
                    .disabled(!model.isConfigured)
            }
        }
        if settingsGroups.isEmpty {
            Text(tr("没有匹配的设置。请尝试“恢复”“限速”或“缓存”。")).foregroundStyle(Workbench.stone).padding(.vertical, 18)
        }
        if settingsGroups.contains(0) {
        settingsSection(tr("启动与通知"), symbol: "power", accessory: {
            Label(tr("更改自动保存"), systemImage: "checkmark.circle")
                .font(Workbench.meta).foregroundStyle(Workbench.stone)
        }) {
            switchRow(tr("登录 Mac 时启动 MochiMount"), hint: (model.loginItemSummary),
                      binding: Binding(get: { model.loginItemEnabled }, set: { model.setLoginItemEnabled($0) }),
                      showLoginSettings: true)
            settingRule
            switchRow(tr("登录时隐藏主窗口"), hint: tr("登录后只在菜单栏运行。打开窗口时显示程序坞图标，关闭最后一个窗口后收起。"), binding: $hideMainWindowAtLogin)
            settingRule
            switchRow(tr("打开 MochiMount 时启用访达位置"), hint: tr("使用已保存的 WebDAV 连接。"), binding: preference(\.mountOnLaunch)).disabled(model.isBusy)
            settingRule
            switchRow(tr("同步失败或出现冲突时通知我"), hint: (workspace.notificationStatusText),
                      binding: Binding(get: { workspace.failureNotificationsEnabled }, set: { workspace.setFailureNotificationsEnabled($0) }))
        }
        .onAppear { model.refreshLoginItem(); workspace.refreshNotificationStatus() }
        }
        if settingsGroups.contains(1) {
        settingsSection(tr("访问与恢复"), symbol: "arrow.triangle.2.circlepath") {
            switchRow(tr("只读模式"), hint: accessHint, binding: Binding(
                get: { model.readOnly }, set: { _ in navigation.confirmReadOnly = true }),
                locked: model.isMounted || model.nativeFinderBusy || model.finderNeedsRepair || model.canCancelRecovery)
            settingRule
            switchRow(tr("中断后自动恢复"), hint: tr("网络恢复或 Mac 唤醒后检查云盘服务，并刷新访达位置。"), binding: preference(\.reconnectAfterInterruption))
            settingRule
            preferencePicker(tr("服务检查间隔"), help: tr("访达位置启用时定期检查 WebDAV 服务。")) {
                Picker(tr("服务检查间隔"), selection: preference(\.healthIntervalSeconds)) {
                    ForEach(MountPreferences.healthIntervalChoices, id: \.self) { value in
                        Text(tr("\(value / 60) 分钟")).tag(value)
                    }
                }.labelsHidden()
            }
        }
        .disabled(model.isBusy)
        }
        if settingsGroups.contains(2) {
        settingsSection(tr("下载与磁盘"), symbol: "externaldrive") {
            preferencePicker(tr("临时下载保留时间"), help: tr("闲置的临时下载到期后可释放；标记为“长期保留”的文件继续保存在本机。")) {
                Picker(tr("临时下载保留时间"), selection: preference(\.finderCacheHours)) {
                    ForEach(MountPreferences.finderCacheHourChoices, id: \.self) { value in
                        if value == 24 { Text(tr("24 小时")).tag(value) }
                        else { Text(tr("\(value / 24) 天")).tag(value) }
                    }
                }.labelsHidden()
            }
            settingRule
            preferencePicker(tr("磁盘可用空间阈值"), help: tr("可用空间低于阈值时，访达与应用会优先释放最久未使用的未固定副本。长期保留和待同步项目会保留。")) {
                Picker(tr("磁盘可用空间阈值"), selection: preference(\.diskReserveGiB)) {
                    ForEach(CacheDiskPressure.supportedGiB, id: \.self) { size in
                        if size == 0 { Text(tr("关闭")).tag(size) }
                        else { Text(verbatim: "\(size) GiB").tag(size) }
                    }
                }.labelsHidden()
            }
        }.disabled(model.isBusy)
        }
        if settingsGroups.contains(3) { networkSettings }
        if settingsGroups.contains(4) {
            settingsSection(tr("快捷键与隐私"), symbol: "keyboard") {
                switchRow(tr("菜单栏隐私模式"), hint: tr("收起近期活动和目录名，传输面板只显示操作和进度。"), binding: $policy.privateMenu)
                settingRule
                switchRow(tr("全局搜索快捷键"), hint: (policy.shortcutIssue.isEmpty ? tr("按 ⇧⌥⌘M 搜索本机已索引的云盘文件。") : policy.shortcutIssue),
                          binding: $policy.shortcut)
            }
        }
        if settingsGroups.contains(5) {
            settingsSection(tr("迁移与索引"), symbol: "arrow.up.and.down.text.horizontal") { PortableSettings(cloud: model) }
        }
    }

    private var networkSettings: some View {
        settingsSection(tr("网络与传输"), symbol: "antenna.radiowaves.left.and.right") {
            preferencePicker(tr("传输策略"), help: tr("低流量与低电量会延后非必要后台工作。优先传输仅在有传输时延后后台工作。")) {
                Picker(tr("传输策略"), selection: $policy.mode) {
                    ForEach(NetworkMode.allCases, id: \.self) { Text(MochiLanguage.label($0.rawValue)).tag($0) }
                }.labelsHidden()
            }
            settingRule
            switchRow(tr("自动识别高成本网络和低电量"), hint: (tr("正常模式下跟随 macOS。当前为") + MochiLanguage.label(policy.effective.rawValue) + tr("模式。")),
                      binding: $policy.automatic)
            settingRule
            limitPicker(tr("上传限速"), $policy.upload)
            settingRule
            limitPicker(tr("下载限速"), $policy.download)
            settingRule
            switchRow(tr("优先上传小文件"), hint: tr("同一优先级内，应用上传队列会先处理较小的文件。"), binding: $smallFirst)
            settingRule
            switchRow(tr("大文件仅在夜间开始上传"), hint: tr("1 GB 及以上或大小未知的文件会等到 23:00 至次日 07:00 再开始。"), binding: $largeAtNight)
            settingRule
            preferencePicker(tr("每日流量阈值"), help: tr("达到已记录的流量阈值后，应用会推迟后续上传。当前文件和访达同步不受影响。")) {
                Picker(tr("每日流量阈值"), selection: $dailyLimit) {
                    ForEach([0, 1, 2, 5, 10, 20, 50, 100], id: \.self) { n in
                        Text(n == 0 ? tr("不限制") : "\(n) GB").tag(n)
                    }
                }.labelsHidden()
            }
        }
    }
    private func limitPicker(_ title: String, _ value: Binding<Int>) -> some View {
        preferencePicker(title, help: tr("应用新传输的单任务目标速率。允许短时突发，访达由系统调度。")) {
            Picker(title, selection: value) {
                ForEach(NetworkPolicy.limits, id: \.self) { n in
                    Text(n == 0 ? tr("不限速") : String(n) + " MB/s").tag(n)
                }
            }.labelsHidden()
        }
    }

    private var healthColor: Color {
        switch model.connectionHealth {
        case .healthy: Workbench.verified
        case .offline, .needsAttention: Workbench.warning
        case .checking, .recovering: .accentColor
        case .idle: Workbench.stone
        }
    }

    private func diagnosticRow(_ title: String, _ summary: String, warning: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(title).font(Workbench.label).frame(width: 92, alignment: .leading)
            Text(summary).font(Workbench.note).foregroundStyle(warning ? Workbench.warning : Workbench.stone)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 10)
    }

    @ViewBuilder private var diagnostics: some View {
        let needsLogin = !model.isConfigured || model.authorizationFailureDate != nil
        let ready = model.connectionHealth == .healthy
        settingsSection(tr("连接与同步"), symbol: "waveform.path.ecg") {
            HStack(alignment: .center, spacing: 12) {
                Circle().fill(healthColor).frame(width: 8, height: 8).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.connectionHealth.title).font(Workbench.title)
                    if let next = model.nextRecoveryAt {
                        HStack(spacing: 4) {
                            Text(tr("自动重试倒计时"))
                            let now = Date()
                            Text(timerInterval: now...max(now, next), countsDown: true).monospacedDigit()
                        }.font(Workbench.note).foregroundStyle(Workbench.stone)
                    } else if let last = model.lastCheck {
                        Text(tr("上次检查 \(last.formatted(date: .abbreviated, time: .shortened))"))
                            .font(Workbench.note).foregroundStyle(Workbench.stone)
                    }
                }
                Spacer(minLength: 8)
                if model.canCancelRecovery { Button(tr("停止恢复")) { model.cancelRecovery() }.mochiSecondaryControl() }
                Button(needsLogin ? tr("设置连接") : model.nextRecoveryAt != nil || model.finderNeedsRepair ? tr("立即重试") : tr("运行检查")) {
                    if needsLogin { navigation.page = .connection } else { model.retryNow() }
                }
                .disabled(model.isBusy || model.nativeFinderBusy)
            }.padding(.vertical, 14)
            settingRule
            diagnosticRow(tr("WebDAV 授权"), !model.isConfigured ? tr("请先设置连接") : model.directorySummary,
                          warning: model.authorizationFailureDate != nil)
            settingRule
            diagnosticRow(tr("访达位置"), model.nativeFinderSummary, warning: model.finderNeedsRepair)
            settingRule
            diagnosticRow(tr("同步任务"), tr("\(workspace.activeTransferCount) 项传输中 · \(workspace.activeIssueCount) 项问题待处理"),
                          warning: workspace.activeIssueCount > 0 || workspace.queueNeedsAttention)
            if workspace.queueNeedsAttention {
                settingRule
                diagnosticRow(tr("后台检查"), workspace.queueSummary, warning: true)
            }
            if let review = workspace.lastPendingReview {
                settingRule
                diagnosticRow(tr("访达上次核对"), tr("\(review.checkedAt.formatted(date: .omitted, time: .standard)) · \(review.pending) 项待同步 · \(review.uploading) 项上传中 · \(review.uploadErrors) 项上传异常"),
                              warning: review.uploadErrors > 0)
            }
            if !ready && !model.finderNeedsRepair && !model.healthMessage.isEmpty {
                settingRule
                Text(model.healthMessage).font(Workbench.note).foregroundStyle(healthColor)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled).padding(.vertical, 11)
            }
        }
        settingsSection(tr("健康检查"), symbol: "stethoscope") {
            QueueMessage(workspace: workspace)
            HealthPanel(cloud: model, workspace: workspace, navigate: { raw in
                if let page = CloudPage(rawValue: raw) { navigation.page = page }
            })
        }
        settingsSection(tr("近七天流量"), symbol: "chart.bar.xaxis") {
            TrafficPanel(cloud: model)
        }
        settingsSection(tr("诊断摘要"), symbol: "doc.text.magnifyingglass") {
            VStack(alignment: .leading, spacing: 10) {
                Text(tr("导出用于反馈问题的摘要，自动省略账号、文件名和路径。"))
                    .font(Workbench.note).foregroundStyle(Workbench.stone).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button(tr("版本自检…")) { BuildInfoPanel.show(model: model) }.mochiSecondaryControl()
                    Button(tr("导出摘要…")) { model.exportDiagnostics() }.mochiSecondaryControl()
                }.controlSize(.small)
            }.padding(.vertical, 12)
        }
        settingsSection(tr("本次运行记录"), symbol: "clock", accessory: {
            Button {
                let report = model.events.map { event in
                    [event.date.formatted(date: .numeric, time: .standard), event.title, event.detail,
                     event.resolvedAt.map { tr("已恢复 \($0.formatted(date: .numeric, time: .standard))") } ?? ""]
                        .filter { !$0.isEmpty }.joined(separator: "  ")
                }.joined(separator: "\n")
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                navigation.justCopied = pasteboard.setString(report, forType: .string)
            } label: {
                Label(navigation.justCopied ? tr("已复制") : tr("复制记录"), systemImage: navigation.justCopied ? "checkmark" : "doc.on.doc")
            }
            .controlSize(.small).mochiSecondaryControl().disabled(model.events.isEmpty)
        }) {
            eventList(model.events)
        }
        .onChange(of: model.events) { _, _ in navigation.justCopied = false }
    }

    private var statusLine: some View {
        let level = model.isBusy ? CloudEvent.Level.info : (model.events.first?.level ?? .info)
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: level.symbol).foregroundStyle(level.color)
            Text(model.statusMessage).textSelection(.enabled).contentTransition(.opacity).mochiFeedback(model.statusMessage)
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func eventList(_ events: [CloudEvent]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if events.isEmpty {
                HStack(spacing: 11) {
                    Image(systemName: "clock").font(.title3).foregroundStyle(.secondary)
                    Text(tr("暂无活动记录")).font(.callout).foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.vertical, 14)
            } else {
                ForEach(events) { event in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: event.resolvedAt == nil ? event.level.symbol : "checkmark.circle")
                            .foregroundStyle(event.resolvedAt == nil ? event.level.color : Workbench.verified)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(event.title).font(Workbench.label)
                            if let time = event.resolvedAt {
                                Text(tr("已恢复 · \(time.formatted(date: .abbreviated, time: .shortened))"))
                                    .font(Workbench.note).foregroundStyle(Workbench.verified)
                            }
                            if !event.detail.isEmpty {
                                Text(event.detail).foregroundStyle(Workbench.stone).font(Workbench.note)
                                    .textSelection(.enabled)
                            }
                        }
                        Spacer(minLength: 5)
                        Text(event.date.formatted(date: .abbreviated, time: .shortened))
                            .font(Workbench.meta.monospacedDigit()).foregroundStyle(Workbench.stone).fixedSize()
                    }
                    .padding(.vertical, 11)
                    if event.id != events.last?.id { settingRule.padding(.leading, 26) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func settingsSection<Accessory: View, Content: View>(
        _ title: String, symbol: String,
        @ViewBuilder accessory: () -> Accessory = { EmptyView() }, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Workbench.accent)
                    .frame(width: 25, height: 24)
                    .background(Workbench.sand, in: RoundedRectangle(cornerRadius: 5))
                    .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(Workbench.border, lineWidth: 0.7) }
                    .accessibilityHidden(true)
                Text(title).font(Workbench.section).foregroundStyle(Workbench.ink)
                    .frame(minHeight: 20)
                    .accessibilityAddTraits(.isHeader)
                settingRule
                accessory()
            }
            .padding(.top, 16).padding(.bottom, 4)
            content()
        }
        .padding(.horizontal, 18).padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .mochiPaper(cornerRadius: 16)
    }

    private var settingRule: some View {
        Divider().mochiTrayEdge()
    }

    private var connectionLabelWidth: CGFloat {
        let titles = [tr("服务器地址"), tr("账号"), tr("应用密码")]
        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let widths = titles.map { ($0 as NSString).size(withAttributes: [.font: font]).width }
        return min(175, max(76, ceil(widths.max() ?? 0) + 2))
    }

    private func field<Content: View>(_ title: String, hint: String? = nil, @ViewBuilder control: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(title).font(Workbench.label).lineLimit(1).minimumScaleFactor(0.88)
                .frame(width: connectionLabelWidth, alignment: .leading)
            VStack(alignment: .leading, spacing: 5) {
                control().frame(minHeight: 28)
                if let hint { Text(hint).font(Workbench.note).foregroundStyle(Workbench.stone).fixedSize(horizontal: false, vertical: true) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 12)
    }

    private func settingLabel(_ title: String, _ hint: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(Workbench.label).foregroundStyle(Workbench.ink).frame(minHeight: 18)
            Text(hint).font(Workbench.note).foregroundStyle(Workbench.stone)
                .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 17)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func preferencePicker<Control: View>(_ title: String, help: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 16) {
            settingLabel(title, help)
            control().pickerStyle(.menu).fixedSize().accessibilityLabel(title).accessibilityHint(help)
        }.padding(.vertical, 11)
    }

    private func switchRow(_ title: String, hint: String, binding: Binding<Bool>,
                           locked: Bool = false, showLoginSettings: Bool = false) -> some View {
        HStack(spacing: 16) {
            settingLabel(title, hint).accessibilityHidden(true)
                .contentShape(Rectangle())
                .onTapGesture { if !locked { binding.wrappedValue.toggle() } }
            if showLoginSettings {
                Button { model.openLoginItemSettings() } label: {
                    HStack(spacing: 4) {
                        Text(tr("系统登录项"))
                        Image(systemName: "arrow.up.right").font(Workbench.meta).accessibilityHidden(true)
                    }.frame(minHeight: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain).font(Workbench.note.weight(.medium)).foregroundStyle(Workbench.accent)
                .accessibilityLabel(tr("打开系统登录项设置")).help(tr("打开系统登录项设置"))
                .fixedSize()
            }
            Toggle(title, isOn: binding).labelsHidden().toggleStyle(.switch)
                .accessibilityLabel(title).accessibilityHint(hint)
                .disabled(locked)
        }
        .padding(.vertical, 11)
    }

}

private extension CloudEvent.Level {
    var symbol: String {
        switch self {
        case .info: "info.circle"
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.circle.fill"
        }
    }
    var color: Color {
        switch self {
        case .info: Workbench.stone
        case .success: Workbench.verified
        case .warning: Workbench.warning
        case .error: .red
        }
    }
}
