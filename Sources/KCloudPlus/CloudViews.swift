import AppKit
import SwiftUI

struct CloudEvent: Identifiable, Equatable, Sendable {
    enum Level: Equatable, Sendable { case info, success, warning, error }
    let id = UUID()
    let date: Date
    let title: String
    let detail: String
    let level: Level

    init(_ title: String, detail: String = "", level: Level = .info, date: Date = Date()) {
        self.title = title
        self.detail = detail
        self.level = level
        self.date = date
    }
}

private enum CloudPage: String, Identifiable {
    case trash, files, offline, transfers, issues, storage, overview, connection, advanced, diagnostics
    var id: Self { self }
    var name: String {
        switch self {
        case .files: "应用文件浏览器"
        case .offline: "应用离线副本"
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

@MainActor private final class CloudViewState: ObservableObject {
    @Published var page = CloudPage.overview
    @Published var revealPassword = false
    @Published var confirmForget = false
    @Published var confirmDisableFinder = false
    @Published var justCopied = false
}

@MainActor struct CloudRootView: View {
    @ObservedObject var model: CloudModel
    @ObservedObject var workspace: WorkspaceModel
    @StateObject private var navigation = CloudViewState()
    @ObservedObject private var cache: CacheShelf
    @AppStorage(LoginWindowPreference.key) private var hideMainWindowAtLogin = LoginWindowPreference.defaultValue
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
                .navigationSplitViewColumnWidth(min: 168, ideal: 181, max: 220)
        } detail: {
            detail
                .id(navigation.page)
                .transition(.identity)
                .buttonStyle(MochiButtonStyle())
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Workbench.background)
                .navigationTitle(navigation.page.name)
                .toolbarBackground(Workbench.background, for: .windowToolbar)
                .toolbarBackground(.visible, for: .windowToolbar)
                .toolbar {
                    if model.isBusy { ToolbarItem(placement: .automatic) { ProgressView().controlSize(.small) } }
                    if model.isConfigured && navigation.page != .overview && (navigation.page != .connection || model.isMounted) {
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
        .frame(minWidth: 800, minHeight: 505)
        .onAppear {
            handleNavigation(model.pendingPage)
        }
        .onChange(of: model.pendingPage) { _, value in handleNavigation(value) }
        .onChange(of: navigation.page) { _, _ in navigation.revealPassword = false }
        .onChange(of: model.savedConnectionID) { _, _ in
            if !model.isConfigured || navigation.page == .connection { navigation.page = .overview }
        }
        .onChange(of: activeState) { _, state in
            if state == .key && navigation.page == .advanced {
                model.refreshLoginItem()
                workspace.refreshNotificationStatus()
            }
        }
        .alert("停用访达位置？", isPresented: $navigation.confirmDisableFinder) {
            Button("取消", role: .cancel) {}
            Button("停用位置", role: .destructive) { model.unmount() }
        } message: { Text("macOS 将从访达移除“123云盘”。请先完成正在进行的文件传输。") }
        .alert("移除已保存的连接？", isPresented: $navigation.confirmForget) {
            Button("取消", role: .cancel) {}
            Button("移除连接", role: .destructive) { model.forgetConnection() }
        } message: { Text("MochiMount 将移除本机保存的账号和钥匙串凭证。云盘文件会保留。") }
    }

    @ViewBuilder private var detail: some View {
        switch navigation.page {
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
            FinderTrashPane(model: model).id(String(model.nativeFinderEnabled) + (model.savedConnectionID ?? ""))
        case .issues:
            SyncIssuesPane(workspace: workspace, isConfigured: model.isConfigured, openConnection: { navigation.page = .connection })
        case .storage:
            CacheUsagePane(workspace: workspace, account: model.savedConnectionID, finderEnabled: model.nativeFinderEnabled,
                           openSettings: { navigation.page = .advanced }, openConnection: { navigation.page = .connection },
                           openTransfer: showTransfer)
        case .overview:
            MochiVolumeHome(model: model, workspace: workspace,
                            openConnection: { navigation.page = .connection },
                            openTransfers: { navigation.page = .transfers },
                            openTransfer: showTransfer,
                            openStorage: { navigation.page = .storage },
                            openIssues: { navigation.page = .issues },
                            openSettings: { navigation.page = .advanced },
                            requestDisable: { navigation.confirmDisableFinder = true })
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
                .frame(maxWidth: 684, alignment: .leading)
                .padding(.horizontal, 24).padding(.vertical, 20)
                .frame(maxWidth: .infinity)
            }.mochiScrollEdge()
        }
    }

    private func handleNavigation(_ raw: String?) {
        guard let raw else { return }
        if raw == "home" { navigation.page = .overview }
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
            HStack(spacing: 8) {
                CloudBrandMark(side: 29)
                Text(verbatim: "MochiMount")
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                    .tracking(-0.65)
            }
            .foregroundStyle(Workbench.ink)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .mochiPaper(cornerRadius: 9)
            .padding(.horizontal, 10).padding(.top, 5).padding(.bottom, 10)
            List(selection: Binding<CloudPage?>(get: { navigation.page }, set: { if let p = $0 { navigation.page = p } })) {
                Section {
                    sidebarItem(.overview)
                    sidebarItem(.transfers)
                    sidebarItem(.issues)
                    sidebarItem(.connection)
                    sidebarItem(.advanced)
                } header: { sidebarHeading("工作区") }
                Section {
                    sidebarItem(.files)
                    sidebarItem(.offline)
                    sidebarItem(.trash)
                    sidebarItem(.storage)
                    sidebarItem(.diagnostics)
                } header: { sidebarHeading("辅助工具") }
            }
            .listStyle(.sidebar)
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
        let destination: CloudPage = !configured || health == .needsAttention ? .connection : .diagnostics
        let light: Color = switch health {
        case .healthy: Workbench.verified
        case .offline, .recovering, .needsAttention: .orange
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
                    Text(title).font(.caption.weight(.semibold)).foregroundStyle(Workbench.ink)
                    if configured {
                        Text(model.nativeFinderEnabled ? "访达位置已启用" : "访达位置未启用")
                            .font(.caption2).foregroundStyle(Workbench.stone)
                    }
                }
                Spacer(minLength: 2)
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(Workbench.stone)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14).frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(destination == .connection ? "打开连接管理" : "查看连接诊断")
    }

    private func sidebarHeading(_ title: LocalizedStringKey) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(Workbench.stone)
    }

    private func sidebarItem(_ page: CloudPage) -> some View {
        let selected = navigation.page == page
        let highlighted = selected && activeState == .key
        return Label {
            Text(page.name).foregroundStyle(highlighted ? Color(nsColor: .alternateSelectedControlTextColor) : Workbench.ink)
        } icon: {
            Image(systemName: page.symbol)
                .foregroundStyle(highlighted ? Color(nsColor: .alternateSelectedControlTextColor) : Workbench.stone)
                .symbolEffectsRemoved(reduceMotion || !selected)
                .symbolEffect(.bounce, options: .speed(1.25), value: selected)
        }
        .badge(page == .transfers ? workspace.activeTransferCount : (page == .issues ? workspace.syncIssues.count : 0))
        .tag(page)
    }

    @ViewBuilder private var connection: some View {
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
                        Image(systemName: navigation.revealPassword ? "eye.slash" : "eye").frame(width: 17)
                    }
                    .controlSize(.small)
                    .help(navigation.revealPassword ? "隐藏密码" : "显示密码")
                    .accessibilityLabel(navigation.revealPassword ? "隐藏密码" : "显示密码")
                }
            }
            settingRule
            HStack {
                if let portal = URL(string: "https://www.123pan.com/thirdPartyMount/?source_page=tool") {
                    Link(destination: portal) { Label("获取应用密码", systemImage: "arrow.up.right.square") }
                        .font(.callout).foregroundStyle(Workbench.accent)
                }
                Spacer()
                Button(model.authorizationFailureDate == nil ? "测试并保存" : "重新验证并连接") { navigation.revealPassword = false; model.saveAndTest() }
                    .buttonStyle(MochiButtonStyle())
            }
            .padding(.vertical, 12)
        }
        .disabled(model.isBusy || model.nativeFinderBusy)
        if model.isMounted {
            Label("可以直接更新应用密码。切换账号或服务器前，请先停用访达位置。", systemImage: "info.circle")
                .font(.callout).foregroundStyle(.secondary)
        }
        if !model.statusMessage.isEmpty { statusLine }
        if model.isConfigured && !model.isMounted {
            HStack(spacing: 12) {
                FinderEntryControl(model: model).buttonStyle(MochiButtonStyle())
                Button("返回我的云盘") { navigation.page = .overview }
                    .controlSize(.small).disabled(model.isBusy)
            }
        }
        HStack {
            Label("凭证保存在 macOS 钥匙串中", systemImage: "lock")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            if model.isConfigured {
                Button("移除已保存的连接…") { navigation.confirmForget = true }
                    .controlSize(.small)
                    .foregroundStyle(.secondary)
                    .disabled(model.isMounted || model.isBusy)
            }
        }
    }

    @ViewBuilder private var advanced: some View {
        settingsSection("启动与通知", symbol: "power") {
            switchRow("登录 Mac 时启动 MochiMount", hint: LocalizedStringKey(model.loginItemSummary),
                      binding: Binding(get: { model.loginItemEnabled }, set: { model.setLoginItemEnabled($0) }))
            Button { model.openLoginItemSettings() } label: {
                HStack(spacing: 4) {
                    Text("打开系统登录项设置")
                    Image(systemName: "arrow.up.right").font(.caption2).accessibilityHidden(true)
                }
            }
            .buttonStyle(.plain).font(.caption.weight(.medium)).foregroundStyle(Workbench.accent)
            .padding(.bottom, 10)
            settingRule
            switchRow("登录时隐藏主窗口", hint: "登录后仅显示菜单栏图标，可从菜单栏或程序坞打开主窗口。", binding: $hideMainWindowAtLogin)
            settingRule
            switchRow("打开 MochiMount 时启用访达位置", hint: "使用已保存的 WebDAV 连接。", binding: $model.mountOnLaunch)
            settingRule
            switchRow("同步失败或出现冲突时通知我", hint: LocalizedStringKey("更改立即生效。" + workspace.notificationStatusText),
                      binding: Binding(get: { workspace.failureNotificationsEnabled }, set: { workspace.setFailureNotificationsEnabled($0) }))
        }
        .onAppear { model.refreshLoginItem(); workspace.refreshNotificationStatus() }
        settingsSection("访问与恢复", symbol: "arrow.triangle.2.circlepath") {
            switchRow("只读模式", hint: "限制访达和应用内的云端写入。关闭后实际权限由云盘授权决定。", binding: $model.readOnly)
                .disabled(model.isMounted)
            settingRule
            switchRow("中断后自动恢复", hint: "网络恢复或 Mac 唤醒后检查云盘服务，并刷新访达位置。", binding: $model.reconnectAfterInterruption)
            settingRule
            preferencePicker("服务检查间隔", help: "访达位置启用时定期检查 WebDAV 服务。") {
                Picker("服务检查间隔", selection: $model.healthIntervalSeconds) {
                    ForEach(MountPreferences.healthIntervalChoices, id: \.self) { value in
                        Text("\(value / 60) 分钟").tag(value)
                    }
                }.labelsHidden()
            }
        }
        .disabled(model.isBusy)
        settingsSection("下载与磁盘", symbol: "externaldrive") {
            preferencePicker("临时下载保留时间", help: "闲置的临时下载到期后可释放；标记为“长期保留”的文件继续保存在本机。") {
                Picker("临时下载保留时间", selection: $model.finderCacheHours) {
                    ForEach(MountPreferences.finderCacheHourChoices, id: \.self) { value in
                        if value == 24 { Text("24 小时").tag(value) }
                        else { Text("\(value / 24) 天").tag(value) }
                    }
                }.labelsHidden()
            }
            settingRule
            preferencePicker("磁盘可用空间阈值", help: "可用空间低于阈值时，访达与应用会优先释放最久未使用的未固定副本。长期保留和待同步项目会保留。") {
                Picker("磁盘可用空间阈值", selection: $model.diskReserveGiB) {
                    ForEach(CacheDiskPressure.supportedGiB, id: \.self) { size in
                        if size == 0 { Text("关闭").tag(size) }
                        else { Text(verbatim: "\(size) GiB").tag(size) }
                    }
                }.labelsHidden()
            }
        }.disabled(model.isBusy)
        HStack {
            Text(model.isMounted ? "请先停用访达位置，再切换读写模式。" : "访问与恢复选项保存后生效。")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("保存选项") { model.saveSettings() }
                .buttonStyle(MochiButtonStyle()).disabled(model.isBusy)
        }
        if !model.statusMessage.isEmpty { statusLine }
    }

    private var healthColor: Color {
        switch model.connectionHealth {
        case .healthy: .green
        case .offline, .needsAttention: .orange
        case .checking, .recovering: .blue
        case .idle: .secondary
        }
    }

    @ViewBuilder private var diagnostics: some View {
        settingsSection("连接健康", symbol: "waveform.path.ecg") {
            HStack(alignment: .top, spacing: 12) {
                Circle().fill(healthColor).frame(width: 8, height: 8).padding(.top, 5).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text(model.connectionHealth.title).font(.headline)
                    if !model.healthMessage.isEmpty { Text(model.healthMessage).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
                    if let next = model.nextRecoveryAt {
                        Text("下次重试 \(next.formatted(date: .omitted, time: .standard))")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if model.canCancelRecovery { Button("停止恢复") { model.cancelRecovery() } }
            }.padding(.vertical, 12)
            settingRule
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("测试 WebDAV 连接").font(.body.weight(.medium))
                    if let last = model.lastCheck {
                        Text("上次检查 \(last.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text(model.isConfigured ? "检查已保存连接的账号验证和目录读取。" : "请先在连接设置中验证并保存账号。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                Button(model.isConfigured ? "运行检查" : "设置连接") {
                    if model.isConfigured { model.testConnection() } else { navigation.page = .connection }
                }
                .disabled(model.isBusy)
            }.padding(.vertical, 12)
        }
        if !model.statusMessage.isEmpty { statusLine }
        settingsSection("诊断摘要", symbol: "doc.text.magnifyingglass") {
            VStack(alignment: .leading, spacing: 10) {
                Text("导出用于反馈问题的摘要，自动省略账号、文件名和路径。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("版本自检…") { BuildInfoPanel.show(model: model) }
                    Button("导出摘要…") { model.exportDiagnostics() }
                }.controlSize(.small)
            }.padding(.vertical, 12)
        }
        settingsSection("本次运行记录", symbol: "clock", accessory: {
            Button {
                let report = model.events.map { event in
                    [event.date.formatted(date: .numeric, time: .standard), event.title, event.detail]
                        .filter { !$0.isEmpty }.joined(separator: "  ")
                }.joined(separator: "\n")
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                navigation.justCopied = pasteboard.setString(report, forType: .string)
            } label: {
                Label(navigation.justCopied ? "已复制" : "复制记录", systemImage: navigation.justCopied ? "checkmark" : "doc.on.doc")
            }
            .controlSize(.small).disabled(model.events.isEmpty)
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
                        Image(systemName: event.level.symbol)
                            .foregroundStyle(event.level.color)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(event.title).font(.callout.weight(.medium))
                            if !event.detail.isEmpty {
                                Text(event.detail).foregroundStyle(.secondary).font(.caption)
                                    .textSelection(.enabled)
                            }
                        }
                        Spacer(minLength: 5)
                        Text(event.date, style: .time)
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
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
                    .frame(width: 23, height: 20)
                    .background(Workbench.sand, in: RoundedRectangle(cornerRadius: 5))
                    .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(Workbench.border, lineWidth: 0.7) }
                    .accessibilityHidden(true)
                Text(title).font(.callout.weight(.semibold)).foregroundStyle(Workbench.ink)
                    .accessibilityAddTraits(.isHeader)
                settingRule
                accessory()
            }
            .padding(.top, 14).padding(.bottom, 2)
            content()
        }
        .padding(.horizontal, 20).padding(.bottom, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .mochiPaper()
    }

    private var settingRule: some View {
        Rectangle().fill(Workbench.border.opacity(0.8)).frame(height: 0.75).accessibilityHidden(true)
    }

    private func field<Content: View>(_ title: LocalizedStringKey, hint: String? = nil, @ViewBuilder control: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(title).font(.body.weight(.medium)).frame(width: 76, alignment: .leading)
            VStack(alignment: .leading, spacing: 5) {
                control()
                if let hint { Text(hint).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 12)
    }

    private func preferencePicker<Control: View>(_ title: LocalizedStringKey, help: LocalizedStringKey, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.body.weight(.medium))
                Text(help).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            control().pickerStyle(.menu).fixedSize()
        }.padding(.vertical, 12)
    }

    private func switchRow(_ title: LocalizedStringKey, hint: LocalizedStringKey, binding: Binding<Bool>) -> some View {
        Toggle(isOn: binding) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.body.weight(.medium))
                Text(hint).font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        .accessibilityLabel(title)
        .accessibilityHint(hint)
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
        case .info: .secondary
        case .success: .green
        case .warning: .orange
        case .error: .red
        }
    }
}
