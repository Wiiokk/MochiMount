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
        case .backup: "自动备份"
        case .organize: "整理与历史"
        case .files: "应用文件浏览器"
        case .offline: "应用离线库"
        case .transfers: "传输队列"
        case .trash: "最近删除"
        case .issues: "同步问题"
        case .storage: "本机存储"
        case .overview: "我的云盘"
        case .connection: "连接管理"
        case .advanced: "偏好设置"
        case .diagnostics: "诊断记录"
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
                .navigationSplitViewColumnWidth(min: 176, ideal: 190, max: 236)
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
                                .buttonStyle(.automatic).help("搜索云盘 ⇧⌘F").accessibilityLabel("搜索云盘")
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
        .alert("停用访达位置？", isPresented: $navigation.confirmDisableFinder) {
            Button("取消", role: .cancel) {}
            Button("停用位置", role: .destructive) {
                if let account = navigation.disableAccount { model.unmount(account: account) }
            }
        } message: { Text("macOS 将从访达移除“123云盘”。请先完成正在进行的文件传输。") }
        .alert("还有工作未完成", isPresented: $navigation.showBusyWarning) {
            Button("查看传输队列") { navigation.page = .transfers }
            Button("取消", role: .cancel) {}
        } message: {
            Text("请等文件传输、校验或备份完成后再操作。访达位置和已保存的连接保持不变。")
        }
        .alert("移除已保存的连接？", isPresented: $navigation.confirmForget) {
            Button("取消", role: .cancel) {}
            Button("移除连接", role: .destructive) { model.forgetConnection() }
        } message: { Text("MochiMount 将移除本机保存的账号和钥匙串凭证。云盘文件会保留。") }
        .alert(model.readOnly ? "允许写入云盘？" : "切换为只读模式？", isPresented: $navigation.confirmReadOnly) {
            Button("取消", role: .cancel) {}
            Button(model.readOnly ? "允许写入" : "切换为只读") {
                model.changeSetting(\.readOnly, to: !model.readOnly)
            }
        } message: {
            Text(model.readOnly
                 ? "应用将按 123 云盘授权范围允许上传、改名和删除。下次启用访达位置时同步应用。"
                 : "应用将限制上传、改名和删除。下次启用访达位置时同步应用。")
        }
        .alert("偏好设置未保存", isPresented: Binding(get: { model.settingsFailure != nil },
                                                set: { if !$0 { model.dismissSettingsFailure() } })) {
            Button("好", role: .cancel) {}
        } message: { Text("已恢复原来的选项。\(model.settingsFailure ?? "")") }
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
            SyncIssuesPane(workspace: workspace, isConfigured: model.isConfigured, openConnection: { navigation.page = .connection })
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
                } header: { sidebarHeading("工作区") }
                Section {
                    sidebarItem(.connection)
                    sidebarItem(.advanced)
                } header: { sidebarHeading("管理") }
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
        .accessibilityElement(children: .contain).accessibilityLabel("工作区导航")
    }

    private var connectionIndicator: some View {
        let health = model.connectionHealth
        let configured = model.isConfigured
        let title = configured ? (health == .idle ? "已保存连接" : health.title) : "尚未设置连接"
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
                        Text(model.finderNeedsRepair ? "访达位置未就绪" : workspace.finderStatusStale ? "访达进度待更新" : model.nativeFinderEnabled ? "访达位置已启用" :
                                model.nativeFinderRegistered ? "等待访达授权" : "访达位置未启用")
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
        .buttonStyle(.plain).help(destination == .connection ? "打开连接管理" : "查看连接诊断")
    }

    private func sidebarHeading(_ title: LocalizedStringKey) -> some View {
        Text(title).font(Workbench.meta.weight(.semibold)).foregroundStyle(Workbench.stone)
    }

    private func sidebarItem(_ page: CloudPage) -> some View {
        let selected = navigation.page == page
        // Let the system match the foreground to the actual row emphasis.
        // A key window can contain an unfocused, pale inactive sidebar.
        return Label {
            let text = Text(page.name).font(.body.weight(selected ? .semibold : .regular))
            if selected && activeState == .key { text }
            else { text.foregroundStyle(Workbench.ink) }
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
        .accessibilityValue(done ? "已完成" : active ? "当前步骤" : "未完成")
    }

    @ViewBuilder private var connection: some View {
        let authorized = canUseSavedProfile && model.authorizationFailureDate == nil
        let entered = authorized || !model.username.isEmpty && !model.password.isEmpty
        if !model.nativeFinderEnabled || model.authorizationFailureDate != nil {
            HStack(spacing: 12) {
                connectionStep("填写应用密码", number: 1, done: entered, active: !entered)
                settingRule.frame(maxWidth: 54)
                connectionStep("验证授权目录", number: 2, done: authorized, active: entered && !authorized)
                settingRule.frame(maxWidth: 54)
                connectionStep("启用访达", number: 3, done: authorized && model.nativeFinderEnabled,
                               active: authorized && !model.nativeFinderEnabled)
            }.frame(maxWidth: .infinity).padding(.top, 4)
        }
        settingsSection("123云盘 WebDAV", symbol: "network") {
            field("服务器地址") {
                TextField("https://webdav.123pan.cn/webdav", text: $model.endpoint)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .accessibilityLabel("WebDAV 服务器地址").disabled(model.isMounted)
            }
            settingRule
            field("账号", hint: "填写 123 云盘授权页显示的账号。") {
                TextField("123 云盘账号", text: $model.username)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("WebDAV 账号").disabled(model.isMounted)
            }
            settingRule
            field("应用密码", hint: model.authorizationFailureDate != nil ? "重新输入应用密码即可恢复当前访达位置及待传输项目。" : model.isConfigured ? "沿用同一服务器和账号时可留空。" : "在 123 云盘网页版打开“工具中心 → 第三方挂载 → 添加应用”，复制生成的应用密码。") {
                HStack(spacing: 8) {
                    Group {
                        if navigation.revealPassword {
                            TextField("应用密码", text: $model.password)
                        } else {
                            SecureField("应用密码", text: $model.password)
                        }
                    }
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("WebDAV 应用密码")
                    Button { navigation.revealPassword.toggle() } label: {
                        Image(systemName: navigation.revealPassword ? "eye.slash" : "eye").frame(width: 28, height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).foregroundStyle(Workbench.stone)
                    .help(navigation.revealPassword ? "隐藏密码" : "显示密码")
                    .accessibilityLabel(navigation.revealPassword ? "隐藏密码" : "显示密码")
                }
            }
            settingRule
            HStack {
                if let portal = URL(string: "https://www.123pan.com/thirdPartyMount/?source_page=tool") {
                    Link(destination: portal) { Label("获取应用密码", systemImage: "arrow.up.right.square").frame(minHeight: 28) }
                        .buttonStyle(.plain).font(Workbench.note.weight(.medium)).foregroundStyle(Workbench.accent)
                }
                Spacer()
                Button(model.authorizationFailureDate == nil ? "测试并保存" : "重新验证并连接") { navigation.revealPassword = false; model.saveAndTest() }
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
            Label("可直接更新应用密码。切换账号或服务器前，请先停用访达位置。", systemImage: "info.circle")
                .font(Workbench.note).foregroundStyle(Workbench.stone)
        }
        HStack {
            Label("凭证保存在 macOS 钥匙串中", systemImage: "lock")
                .font(Workbench.meta).foregroundStyle(Workbench.stone)
            Spacer()
            if model.isConfigured {
                Button("移除已保存的连接…") {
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

    private var accessHint: LocalizedStringKey {
        if model.finderNeedsRepair { return "请先在诊断记录中检查访达位置，再切换读写模式。" }
        if model.isMounted { return "请先在「我的云盘」停用访达位置，再切换读写模式。" }
        if model.canCancelRecovery { return "请先停止恢复，再切换读写模式。" }
        return "限制访达和应用内的云端写入。关闭后按云盘授权读写。"
    }

    private var settingsGroups: Set<Int> {
        let catalog = ["启动与通知 mac 登录 启动 隐藏主窗口 打开 访达位置 开机 自动挂载 同步失败 冲突 通知",
                       "访问与恢复 只读模式 允许写入 网络 自动恢复 中断 断网 检查间隔",
                       "下载与磁盘 临时下载保留时间 缓存 磁盘可用空间阈值 智能 文档 视频 压缩包 高频 常用",
                       "网络与传输 上传 下载 策略 流量 低电量 限速 热点 自动识别 优先 排队 小文件 大文件 夜间 1 GB 队列 每日 阈值",
                       "快捷键与隐私 菜单栏 文件名 隐藏 投屏 快速搜索 组合键",
                       "迁移与索引 导入 导出 设置 备份 保护规则 常用目录 清除 搜索索引",
                       "更多工具 自动备份 整理与历史 应用文件浏览器 应用离线库 诊断记录 整包核对 历史版本"]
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
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) { scopePicker; settingsSearch.frame(minWidth: 178) }
            VStack(spacing: 12) { settingsSearch; scopePicker }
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
        Picker("设置分组", selection: $navigation.settingsScope) {
            Text("通用").tag(1)
            Text("存储与传输").tag(2)
            Text("隐私与迁移").tag(3)
            Text("更多工具").tag(4)
        }.labelsHidden().pickerStyle(.segmented).frame(width: 330)
            .disabled(!navigation.settingsFilter.isEmpty)
    }

    private var settingsSearch: some View {
        HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(Workbench.stone)
            TextField("搜索偏好设置", text: $navigation.settingsFilter).textFieldStyle(.plain)
            if !navigation.settingsFilter.isEmpty {
                Button { navigation.settingsFilter = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(Workbench.stone).accessibilityLabel("清空搜索")
            }
        }.padding(.horizontal, 12).frame(height: 34).mochiPaper(cornerRadius: 10)
    }

    @ViewBuilder private var settingsContent: some View {
        if settingsGroups.contains(6) {
            settingsSection("更多工具", symbol: "wrench.and.screwdriver") {
                ForEach([CloudPage.backup, .organize, .files, .offline, .diagnostics]) { page in
                    toolRow(page.name, symbol: page.symbol) { navigation.page = page }
                    settingRule
                }
                toolRow("整包核对", symbol: "checklist") { DeliveryDesk.show(workspace: workspace) }
                    .disabled(!model.isConfigured)
                settingRule
                toolRow("历史版本", symbol: "clock.arrow.circlepath") { model.pendingPage = "versions" }
                    .disabled(!model.isConfigured)
            }
        }
        if settingsGroups.isEmpty {
            Text("没有匹配的设置。请尝试“恢复”“限速”或“缓存”。").foregroundStyle(Workbench.stone).padding(.vertical, 18)
        }
        if settingsGroups.contains(0) {
        settingsSection("启动与通知", symbol: "power", accessory: {
            Label("更改自动保存", systemImage: "checkmark.circle")
                .font(Workbench.meta).foregroundStyle(Workbench.stone)
        }) {
            switchRow("登录 Mac 时启动 MochiMount", hint: LocalizedStringKey(model.loginItemSummary),
                      binding: Binding(get: { model.loginItemEnabled }, set: { model.setLoginItemEnabled($0) }),
                      showLoginSettings: true)
            settingRule
            switchRow("登录时隐藏主窗口", hint: "登录后只在菜单栏运行。打开窗口时显示程序坞图标，关闭最后一个窗口后收起。", binding: $hideMainWindowAtLogin)
            settingRule
            switchRow("打开 MochiMount 时启用访达位置", hint: "使用已保存的 WebDAV 连接。", binding: preference(\.mountOnLaunch)).disabled(model.isBusy)
            settingRule
            switchRow("同步失败或出现冲突时通知我", hint: LocalizedStringKey(workspace.notificationStatusText),
                      binding: Binding(get: { workspace.failureNotificationsEnabled }, set: { workspace.setFailureNotificationsEnabled($0) }))
        }
        .onAppear { model.refreshLoginItem(); workspace.refreshNotificationStatus() }
        }
        if settingsGroups.contains(1) {
        settingsSection("访问与恢复", symbol: "arrow.triangle.2.circlepath") {
            switchRow("只读模式", hint: accessHint, binding: Binding(
                get: { model.readOnly }, set: { _ in navigation.confirmReadOnly = true }),
                locked: model.isMounted || model.nativeFinderBusy || model.finderNeedsRepair || model.canCancelRecovery)
            settingRule
            switchRow("中断后自动恢复", hint: "网络恢复或 Mac 唤醒后检查云盘服务，并刷新访达位置。", binding: preference(\.reconnectAfterInterruption))
            settingRule
            preferencePicker("服务检查间隔", help: "访达位置启用时定期检查 WebDAV 服务。") {
                Picker("服务检查间隔", selection: preference(\.healthIntervalSeconds)) {
                    ForEach(MountPreferences.healthIntervalChoices, id: \.self) { value in
                        Text("\(value / 60) 分钟").tag(value)
                    }
                }.labelsHidden()
            }
        }
        .disabled(model.isBusy)
        }
        if settingsGroups.contains(2) {
        settingsSection("下载与磁盘", symbol: "externaldrive") {
            preferencePicker("临时下载保留时间", help: "闲置的临时下载到期后可释放；标记为“长期保留”的文件继续保存在本机。") {
                Picker("临时下载保留时间", selection: preference(\.finderCacheHours)) {
                    ForEach(MountPreferences.finderCacheHourChoices, id: \.self) { value in
                        if value == 24 { Text("24 小时").tag(value) }
                        else { Text("\(value / 24) 天").tag(value) }
                    }
                }.labelsHidden()
            }
            settingRule
            preferencePicker("磁盘可用空间阈值", help: "可用空间低于阈值时，访达与应用会优先释放最久未使用的未固定副本。长期保留和待同步项目会保留。") {
                Picker("磁盘可用空间阈值", selection: preference(\.diskReserveGiB)) {
                    ForEach(CacheDiskPressure.supportedGiB, id: \.self) { size in
                        if size == 0 { Text("关闭").tag(size) }
                        else { Text(verbatim: "\(size) GiB").tag(size) }
                    }
                }.labelsHidden()
            }
        }.disabled(model.isBusy)
        }
        if settingsGroups.contains(3) { networkSettings }
        if settingsGroups.contains(4) {
            settingsSection("快捷键与隐私", symbol: "keyboard") {
                switchRow("菜单栏隐私模式", hint: "收起近期活动和目录名，传输面板只显示操作和进度。", binding: $policy.privateMenu)
                settingRule
                switchRow("全局搜索快捷键", hint: LocalizedStringKey(policy.shortcutIssue.isEmpty ? "按 ⇧⌥⌘M 搜索本机已索引的云盘文件。" : policy.shortcutIssue),
                          binding: $policy.shortcut)
            }
        }
        if settingsGroups.contains(5) {
            settingsSection("迁移与索引", symbol: "arrow.up.and.down.text.horizontal") { PortableSettings(cloud: model) }
        }
    }

    private var networkSettings: some View {
        settingsSection("网络与传输", symbol: "antenna.radiowaves.left.and.right") {
            preferencePicker("传输策略", help: "低流量与低电量会延后非必要后台工作。优先传输仅在有传输时延后后台工作。") {
                Picker("传输策略", selection: $policy.mode) {
                    ForEach(NetworkMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden()
            }
            settingRule
            switchRow("自动识别高成本网络和低电量", hint: LocalizedStringKey("正常模式下跟随 macOS。当前为" + policy.effective.rawValue + "模式。"),
                      binding: $policy.automatic)
            settingRule
            limitPicker("上传限速", $policy.upload)
            settingRule
            limitPicker("下载限速", $policy.download)
            settingRule
            switchRow("优先上传小文件", hint: "同一优先级内，应用上传队列会先处理较小的文件。", binding: $smallFirst)
            settingRule
            switchRow("大文件仅在夜间开始上传", hint: "1 GB 及以上或大小未知的文件会等到 23:00 至次日 07:00 再开始。", binding: $largeAtNight)
            settingRule
            preferencePicker("每日流量阈值", help: "达到已记录的流量阈值后，应用会推迟后续上传。当前文件和访达同步不受影响。") {
                Picker("每日流量阈值", selection: $dailyLimit) {
                    ForEach([0, 1, 2, 5, 10, 20, 50, 100], id: \.self) { n in
                        Text(n == 0 ? "不限制" : "\(n) GB").tag(n)
                    }
                }.labelsHidden()
            }
        }
    }
    private func limitPicker(_ title: LocalizedStringKey, _ value: Binding<Int>) -> some View {
        preferencePicker(title, help: "应用新传输的单任务目标速率。允许短时突发，访达由系统调度。") {
            Picker(title, selection: value) {
                ForEach(NetworkPolicy.limits, id: \.self) { n in
                    Text(n == 0 ? "不限速" : String(n) + " MB/s").tag(n)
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
        settingsSection("连接与同步", symbol: "waveform.path.ecg") {
            HStack(alignment: .center, spacing: 12) {
                Circle().fill(healthColor).frame(width: 8, height: 8).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.connectionHealth.title).font(Workbench.title)
                    if let next = model.nextRecoveryAt {
                        HStack(spacing: 4) {
                            Text("自动重试倒计时")
                            let now = Date()
                            Text(timerInterval: now...max(now, next), countsDown: true).monospacedDigit()
                        }.font(Workbench.note).foregroundStyle(Workbench.stone)
                    } else if let last = model.lastCheck {
                        Text("上次检查 \(last.formatted(date: .abbreviated, time: .shortened))")
                            .font(Workbench.note).foregroundStyle(Workbench.stone)
                    }
                }
                Spacer(minLength: 8)
                if model.canCancelRecovery { Button("停止恢复") { model.cancelRecovery() }.mochiSecondaryControl() }
                Button(needsLogin ? "设置连接" : model.nextRecoveryAt != nil || model.finderNeedsRepair ? "立即重试" : "运行检查") {
                    if needsLogin { navigation.page = .connection } else { model.retryNow() }
                }
                .disabled(model.isBusy || model.nativeFinderBusy)
            }.padding(.vertical, 14)
            settingRule
            diagnosticRow("WebDAV 授权", !model.isConfigured ? "请先设置连接" : model.directorySummary,
                          warning: model.authorizationFailureDate != nil)
            settingRule
            diagnosticRow("访达位置", model.nativeFinderSummary, warning: model.finderNeedsRepair)
            settingRule
            diagnosticRow("同步任务", "\(workspace.activeTransferCount) 项传输中 · \(workspace.activeIssueCount) 项问题待处理",
                          warning: workspace.activeIssueCount > 0)
            if let review = workspace.lastPendingReview {
                settingRule
                diagnosticRow("访达上次核对", "\(review.checkedAt.formatted(date: .omitted, time: .standard)) · \(review.pending) 项待同步 · \(review.uploading) 项上传中 · \(review.uploadErrors) 项上传异常",
                              warning: review.uploadErrors > 0)
            }
            if !ready && !model.finderNeedsRepair && !model.healthMessage.isEmpty {
                settingRule
                Text(model.healthMessage).font(Workbench.note).foregroundStyle(healthColor)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled).padding(.vertical, 11)
            }
        }
        settingsSection("健康检查", symbol: "stethoscope") {
            QueueMessage(workspace: workspace)
            HealthPanel(cloud: model, workspace: workspace, navigate: { raw in
                if let page = CloudPage(rawValue: raw) { navigation.page = page }
            })
        }
        settingsSection("近七天流量", symbol: "chart.bar.xaxis") {
            TrafficPanel(cloud: model)
        }
        settingsSection("诊断摘要", symbol: "doc.text.magnifyingglass") {
            VStack(alignment: .leading, spacing: 10) {
                Text("导出用于反馈问题的摘要，自动省略账号、文件名和路径。")
                    .font(Workbench.note).foregroundStyle(Workbench.stone).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("版本自检…") { BuildInfoPanel.show(model: model) }.mochiSecondaryControl()
                    Button("导出摘要…") { model.exportDiagnostics() }.mochiSecondaryControl()
                }.controlSize(.small)
            }.padding(.vertical, 12)
        }
        settingsSection("本次运行记录", symbol: "clock", accessory: {
            Button {
                let report = model.events.map { event in
                    [event.date.formatted(date: .numeric, time: .standard), event.title, event.detail,
                     event.resolvedAt.map { "已恢复 \($0.formatted(date: .numeric, time: .standard))" } ?? ""]
                        .filter { !$0.isEmpty }.joined(separator: "  ")
                }.joined(separator: "\n")
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                navigation.justCopied = pasteboard.setString(report, forType: .string)
            } label: {
                Label(navigation.justCopied ? "已复制" : "复制记录", systemImage: navigation.justCopied ? "checkmark" : "doc.on.doc")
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
                    Text("暂无活动记录").font(.callout).foregroundStyle(.secondary)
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
                                Text("已恢复 · \(time.formatted(date: .abbreviated, time: .shortened))")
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
        _ title: LocalizedStringKey, symbol: String,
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

    private func field<Content: View>(_ title: LocalizedStringKey, hint: String? = nil, @ViewBuilder control: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(title).font(Workbench.label).frame(width: 76, alignment: .leading)
            VStack(alignment: .leading, spacing: 5) {
                control().frame(minHeight: 28)
                if let hint { Text(hint).font(Workbench.note).foregroundStyle(Workbench.stone).fixedSize(horizontal: false, vertical: true) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 12)
    }

    private func settingLabel(_ title: LocalizedStringKey, _ hint: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(Workbench.label).foregroundStyle(Workbench.ink).frame(minHeight: 18)
            Text(hint).font(Workbench.note).foregroundStyle(Workbench.stone)
                .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 17)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func preferencePicker<Control: View>(_ title: LocalizedStringKey, help: LocalizedStringKey, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 16) {
            settingLabel(title, help)
            control().pickerStyle(.menu).fixedSize().accessibilityLabel(title).accessibilityHint(help)
        }.padding(.vertical, 11)
    }

    private func switchRow(_ title: LocalizedStringKey, hint: LocalizedStringKey, binding: Binding<Bool>,
                           locked: Bool = false, showLoginSettings: Bool = false) -> some View {
        HStack(spacing: 16) {
            settingLabel(title, hint).accessibilityHidden(true)
                .contentShape(Rectangle())
                .onTapGesture { if !locked { binding.wrappedValue.toggle() } }
            if showLoginSettings {
                Button { model.openLoginItemSettings() } label: {
                    HStack(spacing: 4) {
                        Text("系统登录项")
                        Image(systemName: "arrow.up.right").font(Workbench.meta).accessibilityHidden(true)
                    }.frame(minHeight: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain).font(Workbench.note.weight(.medium)).foregroundStyle(Workbench.accent)
                .accessibilityLabel("打开系统登录项设置").help("打开系统登录项设置")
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
