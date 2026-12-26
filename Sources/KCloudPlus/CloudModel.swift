import AppKit
import Combine
import Foundation
import Network
import ServiceManagement

@MainActor
final class CloudModel: ObservableObject {
    @Published var endpoint = ConnectionProfile.defaultEndpoint
    @Published var username = ""
    @Published var password = ""
    @Published private(set) var nativeFinderRegistered = false
    @Published private(set) var nativeFinderEnabled = false
    @Published private(set) var nativeFinderBusy = false
    @Published private(set) var finderNeedsRepair = false
    @Published private(set) var directorySummary = tr("尚未检查")
    @Published private(set) var nativeFinderSummary = tr("启用后，可在访达的「位置」中打开 123云盘。")
    private var nativeRoot: URL?
    var finderRoot: URL? { nativeFinderEnabled ? nativeRoot : nil }
    @Published private(set) var latencyMS: Int?
    private var nativeConfiguredAccount: String?
    private var authorizationAwaitingFinder: String?
    private var activationWatch: Task<Void, Never>?
    private var lastInspection: (account: String, time: TimeInterval)?
    private var openingFinder = false
    private var lastFinderOpen = -Double.infinity
    weak var workspace: WorkspaceModel?
    @Published private(set) var detachFailure: String?
    @Published var volumeName = MountPreferences().volumeName
    @Published var mountDirectory = MountPreferences.defaultDirectory
    @Published var readOnly = false
    @Published private(set) var loginItemEnabled = false
    @Published private(set) var loginItemSummary = ""
    @Published var mountOnLaunch = false
    @Published var reconnectAfterInterruption = true
    @Published var finderCacheHours = MountPreferences.defaultFinderCacheHours
    @Published var healthIntervalSeconds = MountPreferences.defaultHealthIntervalSeconds
    @Published var diskReserveGiB = 0
    @Published private(set) var authorizationFailureDate: Date?
    @Published private(set) var connectionHealth: ConnectionHealth = .idle
    @Published private(set) var healthMessage = tr("启用访达位置后将定期检查授权目录。")
    @Published private(set) var nextRecoveryAt: Date?
    var canCancelRecovery: Bool { !isMounted && intent == .recovering && !isBusy && !nativeFinderBusy }
    var savedConnectionID: String? { configuration.profile?.credentialID }
    var savedProfile: ConnectionProfile? { configuration.profile }
    @Published var pendingPage: String?
    @Published private(set) var mountedPath: String?
    @Published private(set) var actualReadOnly: Bool?
    @Published private(set) var isBusy = false
    @Published private(set) var statusMessage = ""
    @Published private(set) var settingsFailure: String?
    @Published private(set) var lastCheck: Date?
    @Published private(set) var events: [CloudEvent] = []
    @Published private var configuration = AppConfiguration()

    var isConfigured: Bool { configuration.profile != nil }
    var isMounted: Bool { mountedPath != nil }
    var savedEndpoint: String { configuration.profile?.endpoint.absoluteString ?? "" }
    var savedVolumeName: String { "123云盘" }
    var savedReadOnly: Bool { configuration.mount.readOnly }
    var savedFinderCacheHours: Int { configuration.mount.finderCacheHours }
    var savedDiskReserveGiB: Int { configuration.mount.diskReserveGiB }
    var issueNotificationsEnabled: Bool { configuration.mount.issueNotifications }
    var savedMountDirectory: String { configuration.mount.directory }
    var readyForManagedUpload: Bool { authorizationFailureDate == nil && !sleeping && canReachNetwork && connectionHealth != .needsAttention }

    private let file: URL
    private var observers = Set<AnyCancellable>()
    private var started = false
    private let monitor = NWPathMonitor()
    private var networkAvailable: Bool?
    private var lastRoute: [String] = []
    private var sleeping = false
    private var startupChecked = false
    private var credentials: DAVAccessCredentials?
    private var watch: Task<Void, Never>?
    private var scheduledCheck: ConnectionRecoveryPolicy.CheckSchedule?
    private var policy = ConnectionRecoveryPolicy()

    private var intent: MountIntent? {
        guard let record = configuration.intentRecord,
              record.credentialID == savedConnectionID,
              record.mountPath == configuration.mount.target.path,
              record.readOnly == configuration.mount.readOnly else { return nil }
        return record.intent
    }

    private var canReachNetwork: Bool {
        if let host = configuration.profile?.endpoint.host?.lowercased(),
           ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host) { return true }
        return networkAvailable == true
    }

    deinit { monitor.cancel(); watch?.cancel(); activationWatch?.cancel() }

    init(file: URL? = nil) {
        self.file = file ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("KCloud+/configuration.json")
        do {
            let data = try Data(contentsOf: self.file)
            configuration = try JSONDecoder().decode(AppConfiguration.self, from: data)
            configuration.mount = try configuration.mount.validated()
            if let profile = configuration.profile {
                _ = try ConnectionProfile.validatedEndpoint(profile.endpoint.absoluteString)
                endpoint = profile.endpoint.absoluteString
                username = profile.username
            }
            applyMountFields()
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            // The first launch starts with the provider's published DAV endpoint.
        } catch {
            configuration = AppConfiguration()
            record(tr("无法载入本地配置"), tr("请重新设置连接后再试。"), .error)
        }
    }

    func refreshLoginItem() {
        let state = SMAppService.mainApp.status
        let enabled = state == .enabled || state == .requiresApproval
        if loginItemEnabled != enabled { loginItemEnabled = enabled }
        let summary: String
        switch state {
        case .enabled: summary = tr("已加入 macOS 登录项")
        case .requiresApproval: summary = tr("需要在系统设置中允许 MochiMount 登录时打开")
        case .notRegistered: summary = tr("登录 Mac 时保持关闭")
        case .notFound: summary = tr("请从固定位置打开完整的 MochiMount.app 再设置")
        @unknown default: summary = tr("请在系统设置中查看登录项状态")
        }
        if loginItemSummary != summary { loginItemSummary = summary }
    }

    func setLoginItemEnabled(_ enabled: Bool) {
        let service = SMAppService.mainApp
        do {
            if enabled && service.status != .enabled && service.status != .requiresApproval { try service.register() }
            if !enabled && service.status != .notRegistered { try service.unregister() }
            refreshLoginItem()
        } catch {
            refreshLoginItem()
            loginItemSummary = tr("系统未能更新登录项。\(error.localizedDescription)")
            record(tr("登录项设置失败"), loginItemSummary, .error)
        }
    }

    func refreshNativeFinder() {
        if finderNeedsRepair { retryNow() }
        else { inspectNativeFinder(configure: true) }
    }

    func inspectNativeFinder(configure: Bool = false) {
        guard !isBusy, !nativeFinderBusy, let account = savedConnectionID else { return }
        nativeFinderBusy = true
        Task {
            defer { nativeFinderBusy = false }
            let needsConfirmation = finderNeedsRepair
            do {
                try await syncNativeState(account: account, configure: configure)
                if needsConfirmation, authorizationFailureDate == nil { resumeWatch(soon: true) }
            } catch {
                if savedConnectionID == account { handleFinderFailure(error) }
            }
        }
    }

    private func syncNativeState(account: String, configure: Bool) async throws {
        let state = try await NativeProviderHost.state(account: account)
        try Task.checkCancellation()
        guard savedConnectionID == account else { return }
        nativeRoot = state.root
        mountedPath = state.root?.path
        actualReadOnly = state.root == nil ? nil : savedReadOnly
        nativeFinderRegistered = state.root != nil
        guard nativeFinderRegistered else {
            nativeFinderEnabled = false
            nativeConfiguredAccount = nil
            nativeFinderSummary = tr("启用后，可在访达的「位置」中打开 123云盘。")
            return
        }
        guard state.enabled else {
            nativeFinderEnabled = false
            nativeConfiguredAccount = nil
            nativeFinderSummary = tr("请在访达中打开 123云盘，点按「启用」。系统允许后将自动连接。")
            watchActivation(account: account)
            return
        }
        let mustUpdate = configure || configuration.pendingFinderConfiguration == account
        if !mustUpdate, nativeConfiguredAccount == nil, (try? await NativeProviderHost.configured(account: account)) == true {
            nativeConfiguredAccount = account
        }
        try Task.checkCancellation()
        if mustUpdate || nativeConfiguredAccount != account {
            let c = try accessCredentials()
            guard c.connectionID == account else { throw CancellationError() }
            try await NativeProviderHost.configure(account: account, username: c.username, password: c.password, readOnly: savedReadOnly)
            try Task.checkCancellation()
            guard savedConnectionID == account else { return }
            if configuration.pendingFinderConfiguration == account {
                var next = configuration
                next.pendingFinderConfiguration = nil
                try commit(next)
            }
            nativeConfiguredAccount = account
        }
        lastInspection = (account, ProcessInfo.processInfo.systemUptime)
        nativeFinderEnabled = true
        nativeFinderSummary = savedReadOnly ? tr("已启用 · 只读") : tr("已启用 · 可读写和按需下载")
    }

    private func watchActivation(account: String) {
        guard activationWatch == nil else { return }
        activationWatch = Task { [weak self] in
            defer { self?.activationWatch = nil }
            var interval = 2
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard let self, !Task.isCancelled, self.savedConnectionID == account,
                      self.nativeFinderRegistered, !self.nativeFinderEnabled, !self.finderNeedsRepair else { return }
                if self.isBusy || self.nativeFinderBusy { continue }
                self.inspectNativeFinder()
                interval = min(15, interval + 2)
            }
        }
    }

    private func attachNative(interactive: Bool) async throws {
        let profile = try requireProfile()
        let previousPoint = configuration.mount.target
        if MountService.hasLegacyWebDAVVolume(at: previousPoint) {
            throw CloudFailure(tr("旧版 WebDAV 卷仍在使用这个位置。请等待传输结束，在访达推出旧卷并退出旧版，再启用 123云盘。"))
        }
        let root = try await NativeProviderHost.enable(account: profile.credentialID, endpoint: profile.endpoint)
        try Task.checkCancellation()
        guard savedConnectionID == profile.credentialID else { return }
        saveIntent(.attached)
        nativeRoot = root
        nativeFinderRegistered = true
        mountedPath = root.path
        try await syncNativeState(account: profile.credentialID, configure: true)
        if !nativeFinderEnabled && interactive { openNativeFinder() }
        healthMessage = nativeFinderSummary
        record(tr("已添加访达位置"), nativeFinderSummary, .success)
    }

    func openNativeFinder() {
        guard nativeRoot != nil, !openingFinder, let account = savedConnectionID,
              ProcessInfo.processInfo.systemUptime - lastFinderOpen >= 0.8 else { return }
        openingFinder = true
        Task {
            defer { openingFinder = false }
            do {
                try await NativeProviderHost.open(account: account)
                if savedConnectionID == account { lastFinderOpen = ProcessInfo.processInfo.systemUptime }
            } catch { if savedConnectionID == account { nativeFinderSummary = error.localizedDescription } }
        }
    }

    func openLoginItemSettings() { SMAppService.openSystemSettingsLoginItems() }

    func start() {
        guard !started else { return }
        started = true
        refreshLoginItem()
        let center = NSWorkspace.shared.notificationCenter
        center.publisher(for: NSWorkspace.willSleepNotification).receive(on: RunLoop.main).sink { [weak self] _ in
            guard let self else { return }
            self.sleeping = true
            self.stopWatch()
            if self.isMounted && self.configuration.mount.reconnectAfterInterruption && self.intent == .attached {
                self.saveIntent(.recovering)
            }
        }.store(in: &observers)
        center.publisher(for: NSWorkspace.didWakeNotification).receive(on: RunLoop.main).sink { [weak self] _ in
            guard let self else { return }
            self.sleeping = false
            self.lastInspection = nil
            self.refreshState()
            self.resumeWatch(soon: true)
        }.store(in: &observers)
        nativeFinderBusy = isConfigured
        Task {
            if let key = savedConnectionID {
                do {
                    let recoveryLogin = try? accessCredentials()
                    try await syncNativeState(account: key, configure: false)
                    if ConnectionRecoveryPolicy.wantsMountOnLaunch(record: intent, mounted: isMounted,
                        onLaunch: configuration.mount.mountOnLaunch, reconnect: configuration.mount.reconnectAfterInterruption) {
                        try await attachNative(interactive: false)
                    }
                    if let c = recoveryLogin, c.connectionID == key, savedConnectionID == key,
                       nativeFinderEnabled, !savedReadOnly, let root = nativeRoot {
                        // The app and File Provider each own their sandbox's recovery journals.
                        Task {
                            await ProviderRecovery.recover(c) {
                                let live = try await NativeProviderHost.state(account: key)
                                guard self.savedConnectionID == key, !self.savedReadOnly, self.actualReadOnly != true,
                                      self.nativeFinderEnabled, live.enabled, live.root?.standardizedFileURL == root.standardizedFileURL
                                else { throw DAVFileError.stale }
                            }
                        }
                    }
                } catch {
                    if savedConnectionID == key { handleFinderFailure(error, starting: true) }
                }
            }
            nativeFinderBusy = false
            startupChecked = true
            resumeWatch(soon: nextRecoveryAt == nil)
        }
        monitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            let route = path.availableInterfaces.filter { path.usesInterfaceType($0.type) }.map(\.name).sorted()
            let expensive = path.isExpensive || path.isConstrained
            Task { @MainActor [weak self] in
                NetworkPolicy.shared.update(expensive: expensive, online: available)
                self?.updateNetwork(available, route: route)
            }
        }
        monitor.start(queue: DispatchQueue(label: "KCloudPlus.network-path"))
        resumeWatch(soon: true)
    }

    func refreshState() {
        guard started, startupChecked, !isBusy else { return }
        if finderNeedsRepair { return } // Wait for a full retry instead of masking a failed credential update.
        if nativeFinderEnabled, connectionHealth == .healthy, let lastInspection,
           lastInspection.account == savedConnectionID,
           ProcessInfo.processInfo.systemUptime - lastInspection.time < 12 { return }
        inspectNativeFinder()
    }

    private func didVerifyAuthorization(_ account: String) {
        UserDefaults.standard.set(Date(), forKey: "MochiMount.authRepair." + account)
        if authorizationAwaitingFinder == account || authorizationFailureDate != nil {
            authorizationAwaitingFinder = nil
            NotificationCenter.default.post(name: .init("MochiMountAuthorizationRepaired"), object: account)
        }
    }

    func requireReauthorization(account: String) {
        guard savedConnectionID == account else { return }
        credentials = nil
        if authorizationFailureDate == nil { authorizationFailureDate = Date() }
        if connectionHealth != .needsAttention { connectionHealth = .needsAttention }
        let hint = tr("请在连接管理重新验证应用密码。授权恢复后会继续检查待传输项目。")
        if directorySummary != tr("需要重新授权") { directorySummary = tr("需要重新授权") }
        if healthMessage != hint { healthMessage = hint }
        stopWatch()
    }

    func accessCredentials() throws -> DAVAccessCredentials {
        let profile = try requireProfile()
        if let credentials, credentials.connectionID == profile.credentialID { return credentials }
        let secret: String
        do { secret = try CredentialStore.read(profile.credentialID) }
        catch {
            if ReconnectReason.recognizes(error) { requireReauthorization(account: profile.credentialID) }
            throw error
        }
        let result = DAVAccessCredentials(endpoint: profile.endpoint, username: profile.username,
                                          password: secret, connectionID: profile.credentialID)
        credentials = result
        return result
    }

    func cancelRecovery() {
        guard canCancelRecovery else { return }
        stopWatch()
        saveIntent(.paused)
        finderNeedsRepair = false
        policy.reset()
        connectionHealth = .idle
        healthMessage = tr("已暂停恢复。重新启用访达位置可恢复连接。")
        record(tr("已取消自动重连"), "", .info)
    }

    private func saveIntent(_ desired: MountIntent) {
        guard let id = savedConnectionID else { return }
        let record = MountIntentRecord(credentialID: id, mountPath: configuration.mount.target.path,
                                       readOnly: configuration.mount.readOnly, intent: desired)
        guard configuration.intentRecord != record else { return }
        var next = configuration
        next.intentRecord = record
        do { try commit(next) }
        catch {
            // Preserve the user's decision in this process even if the disk is full.
            configuration = next
            self.record(tr("无法保存访达位置设置"), tr("本次操作已生效，重启后可能需要重新选择。"), .warning)
        }
    }

    private func updateNetwork(_ available: Bool, route: [String]) {
        let initial = networkAvailable == nil
        let before = canReachNetwork
        let routeChanged = lastRoute != route
        networkAvailable = available
        lastRoute = route
        guard authorizationFailureDate == nil, connectionHealth != .needsAttention else { return }
        guard initial || before != canReachNetwork || (available && routeChanged) else { return }
        if !canReachNetwork && (isMounted || intent == .recovering || finderNeedsRepair) {
            stopWatch()
            if isMounted && configuration.mount.reconnectAfterInterruption { saveIntent(.recovering) }
            connectionHealth = .offline
            healthMessage = tr("网络已断开。可继续使用已下载的文件，联网后将重新检查。")
        } else {
            resumeWatch(soon: true)
        }
    }

    private func stopWatch() {
        watch?.cancel()
        watch = nil
        scheduledCheck = nil
        nextRecoveryAt = nil
    }

    private func resumeWatch(soon: Bool = false) {
        guard started, startupChecked, isConfigured, authorizationFailureDate == nil, !isBusy, !sleeping, canReachNetwork,
              connectionHealth != .needsAttention, isMounted || intent == .recovering || finderNeedsRepair else { return }
        let now = Date()
        let schedule = ConnectionRecoveryPolicy.CheckSchedule(soon: soon, retryAt: nextRecoveryAt, mounted: isMounted)
        stopWatch()
        let delay = schedule.delay(from: now, healthIntervalSeconds: NetworkPolicy.shared.deferBackground ? max(600, configuration.mount.healthIntervalSeconds) : configuration.mount.healthIntervalSeconds)
        scheduledCheck = schedule
        if intent == .recovering || finderNeedsRepair || connectionHealth == .recovering {
            connectionHealth = .recovering
            nextRecoveryAt = now.addingTimeInterval(delay)
        }
        watch = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.scheduledCheck = nil
            await self?.checkWatchedConnection()
        }
    }

    private func checkWatchedConnection() async {
        guard !Task.isCancelled, !isBusy, !sleeping, canReachNetwork,
              isMounted || intent == .recovering || finderNeedsRepair else { return }
        guard !nativeFinderBusy else { resumeWatch(soon: true); return }
        await runConnectionCheck(manual: false)
        if !Task.isCancelled { resumeWatch() }
    }

    /// Probe the account and the Finder domain separately. A healthy HTTP
    /// endpoint cannot stand in for a working File Provider configuration.
    private func runConnectionCheck(manual: Bool) async {
        guard let key = savedConnectionID else { return }
        // Retain the last verified state during routine probes. A real failure
        // still changes the status immediately and arms the recovery schedule.
        if manual || connectionHealth != .healthy {
            connectionHealth = .checking
            healthMessage = tr("正在检查云盘连接。")
        }
        nextRecoveryAt = nil
        let check: DAVProbeResult
        do {
            let c = try accessCredentials()
            check = try await DAVProbe.check(endpoint: c.endpoint, username: c.username, password: c.password, timeout: 12)
            try Task.checkCancellation()
        } catch {
            guard !Task.isCancelled, key == savedConnectionID else { return }
            handleWatchFailure(error)
            return
        }
        guard key == savedConnectionID else { return }
        let wasRepairing = authorizationFailureDate != nil || authorizationAwaitingFinder == key
        if !manual && nativeFinderBusy { return }
        noteDirectory(check)
        nativeFinderBusy = true
        defer { nativeFinderBusy = false }
        do {
            // Ask for state first, since a lost reply may have followed a successful registration.
            try await syncNativeState(account: key, configure: wasRepairing || finderNeedsRepair)
            if !isMounted && intent == .recovering { try await attachNative(interactive: false) }
            if nativeFinderEnabled { try await NativeProviderHost.refresh(account: key) }
            try Task.checkCancellation()
            guard savedConnectionID == key else { return }
            if wasRepairing { didVerifyAuthorization(key) }
            markHealthy(check)
            if manual { record(tr("授权目录可读"), tr("HTTP \(check.statusCode) · \(check.latencyMS) ms"), .success, scope: .connection) }
        } catch {
            guard !Task.isCancelled, savedConnectionID == key else { return }
            handleFinderFailure(error)
        }
    }

    private func noteDirectory(_ check: DAVProbeResult) {
        if authorizationFailureDate != nil {
            // The credential was accepted. Retry Finder separately if needed;
            // never ask for the same password twice after a successful probe.
            authorizationAwaitingFinder = savedConnectionID
            authorizationFailureDate = nil
        }
        lastCheck = Date()
        latencyMS = Int(check.latencyMS)
        directorySummary = tr("授权目录可读 · \(check.latencyMS) ms")
        resolveEvents(.connection)
    }

    private func markHealthy(_ check: DAVProbeResult) {
        policy.reset()
        finderNeedsRepair = false
        resolveEvents(.finder)
        connectionHealth = .healthy
        authorizationFailureDate = nil
        healthMessage = tr("授权目录可读 · \(check.latencyMS) ms")
        nextRecoveryAt = nil
        if isMounted { saveIntent(.attached) }
    }

    private func handleFinderFailure(_ error: Error, starting: Bool = false) {
        guard !Task.isCancelled else { return }
        if ReconnectReason.recognizes(error) {
            handleWatchFailure(error)
            return
        }
        nativeConfiguredAccount = nil
        finderNeedsRepair = true
        nativeFinderEnabled = false
        nativeFinderSummary = tr("访达位置未就绪。\(error.localizedDescription)")
        healthMessage = nativeFinderSummary
        let recovery = ConnectionRecoveryPolicy.FinderRecovery(
            record: intent, mounted: isMounted, onLaunch: configuration.mount.mountOnLaunch,
            reconnect: configuration.mount.reconnectAfterInterruption, starting: starting)
        if recovery != .stop && authorizationFailureDate == nil {
            if recovery == .reconnect { saveIntent(.recovering) }
            connectionHealth = networkAvailable == false && !canReachNetwork ? .offline : .recovering
            nextRecoveryAt = policy.retryDate(after: Date())
            resumeWatch()
        } else {
            stopWatch()
            connectionHealth = .needsAttention
        }
        if events.first?.detail != nativeFinderSummary || events.first?.resolvedAt != nil {
            record(tr("需要检查访达位置"), nativeFinderSummary, .warning, scope: .finder)
        } else {
            statusMessage = nativeFinderSummary
        }
    }

    private func handleWatchFailure(_ error: Error) {
        lastCheck = Date()
        directorySummary = tr("未能确认目录可读")
        let attempting = isMounted || intent == .recovering || finderNeedsRepair
        if ConnectionRecoveryPolicy.isTransient(error), attempting {
            if configuration.mount.reconnectAfterInterruption && isMounted { saveIntent(.recovering) }
            connectionHealth = canReachNetwork ? .recovering : .offline
            healthMessage = isMounted ? tr("服务暂时不可达。保留当前挂载，等待重试。") : tr("服务暂时不可达，稍后将再次检查。")
            if canReachNetwork { nextRecoveryAt = policy.retryDate(after: Date()) }
        } else {
            stopWatch()
            connectionHealth = .needsAttention
            if ConnectionRecoveryPolicy.needsAuthorization(error) || ReconnectReason.recognizes(error) {
                directorySummary = tr("需要重新授权")
                if authorizationFailureDate == nil { authorizationFailureDate = Date() }
            }
            healthMessage = error.localizedDescription
        }
        if events.first?.detail != error.localizedDescription || events.first?.resolvedAt != nil {
            record(tr("连接检查未通过"), error.localizedDescription, .warning, scope: .connection)
        } else {
            statusMessage = error.localizedDescription
        }
    }

    func saveAndTest() {
        guard !nativeFinderBusy else { return }
        perform(tr("正在验证连接…")) {
            let url = try ConnectionProfile.validatedEndpoint(self.endpoint)
            let name = self.username.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw CloudFailure(tr("请输入 WebDAV 授权页显示的账号。")) }
            let old = self.configuration.profile
            var same = old?.matches(endpoint: url, username: name) == true
            guard !self.isMounted || same else { throw CloudFailure(tr("切换账号或服务器前，请先停用访达位置。")) }
            let supplied = self.password
            let secret: String
            if !supplied.isEmpty { secret = supplied }
            else if same, let old { secret = try CredentialStore.read(old.credentialID) }
            else { throw CloudFailure(tr("请输入此账号的 WebDAV 应用密码。")) }

            let check: DAVProbeResult
            do { check = try await DAVProbe.check(endpoint: url, username: name, password: secret) }
            catch {
                // A rejected replacement password does not invalidate the saved credentials.
                if same && supplied.isEmpty { self.handleWatchFailure(error); return }
                throw error
            }
            // The same WebDAV account may own several passwords rooted at different directories.
            if same, let old, !supplied.isEmpty, (try? CredentialStore.read(old.credentialID)) != supplied {
                let alert = NSAlert()
                alert.messageText = tr("这次授权仍指向原来的目录吗？")
                alert.informativeText = tr("同一账号的应用密码可能授权不同文件夹。仅在确认原目录未变时沿用待传任务、离线索引和保护设置。暂时无法确认时请取消。")
                alert.addButton(withTitle: tr("取消"))
                alert.addButton(withTitle: tr("仍是原目录"))
                alert.addButton(withTitle: tr("使用新目录"))
                switch alert.runModal() {
                case .alertSecondButtonReturn: break
                case .alertThirdButtonReturn:
                    guard !self.isMounted && !self.nativeFinderRegistered else {
                        throw CloudFailure(tr("请先等传输完成并停用访达位置，再选择新目录。"))
                    }
                    same = false
                default: return
                }
            }
            // A password rotation on the same account preserves its offline library and Finder identity.
            let id = (same ? old?.credentialID : nil) ?? UUID().uuidString
            if same {
                if !supplied.isEmpty {
                    var pending = self.configuration
                    pending.pendingFinderConfiguration = id
                    try self.commit(pending)
                    try CredentialStore.write(secret, id: id)
                }
            } else {
                if let old {
                    try self.requireIdleWorkspace()
                    try await NativeProviderHost.disable(account: old.credentialID)
                }
                try CredentialStore.write(secret, id: id)
                var next = self.configuration
                next.profile = ConnectionProfile(endpoint: url, username: name, credentialID: id)
                next.intentRecord = nil
                next.pendingFinderConfiguration = id
                do { try self.commit(next) }
                catch { try? CredentialStore.remove(id); throw error }
                self.nativeRoot = nil
                self.nativeFinderRegistered = false
                self.nativeFinderEnabled = false
                self.authorizationFailureDate = nil
                self.authorizationAwaitingFinder = nil
                self.events.removeAll()
            }
            self.nativeConfiguredAccount = nil
            self.credentials = DAVAccessCredentials(endpoint: url, username: name, password: secret, connectionID: id)
            self.noteDirectory(check)
            self.password = ""
            self.endpoint = url.absoluteString
            self.username = name
            if let old, old.credentialID != id {
                do { try CredentialStore.remove(old.credentialID) }
                catch { self.record(tr("旧凭证未能移除"), tr("可在“钥匙串访问”中按账号查找并管理旧条目。"), .warning) }
            }
            do {
                try await self.syncNativeState(account: id, configure: !supplied.isEmpty || self.authorizationAwaitingFinder == id)
            } catch {
                self.handleFinderFailure(error)
                return
            }
            self.didVerifyAuthorization(id)
            self.markHealthy(check)
            self.record(tr("连接已保存"), tr("授权目录可读 · \(check.latencyMS) ms"), .success, scope: .connection)
        }
    }

    func retryNow() {
        guard !nativeFinderBusy, isConfigured else { return }
        perform(tr("正在检查已保存的连接…")) {
            await self.runConnectionCheck(manual: true)
        }
    }

    func testConnection() { retryNow() }

    func changeSetting<Value: Equatable>(_ key: ReferenceWritableKeyPath<CloudModel, Value>, to value: Value) {
        guard !isBusy, self[keyPath: key] != value else { return }
        self[keyPath: key] = value
        saveSettings()
    }

    func dismissSettingsFailure() { settingsFailure = nil }

    func saveSettings() {
        guard !isBusy else { applyMountFields(); return }
        settingsFailure = nil
        do {
            var next = configuration
            let settings = try MountPreferences(volumeName: volumeName, directory: mountDirectory,
                readOnly: readOnly, mountOnLaunch: mountOnLaunch, reconnectAfterInterruption: reconnectAfterInterruption,
                finderCacheHours: finderCacheHours, healthIntervalSeconds: healthIntervalSeconds,
                diskReserveGiB: diskReserveGiB,
                issueNotifications: configuration.mount.issueNotifications).validated()
            let reschedule = scheduledCheck == .regular && settings.healthIntervalSeconds != configuration.mount.healthIntervalSeconds
            if settings.target != configuration.mount.target || settings.readOnly != configuration.mount.readOnly {
                guard !isMounted && !nativeFinderBusy && !finderNeedsRepair && intent != .recovering else {
                    throw CloudFailure(tr("请先确认并停用访达位置，再更改访问模式。"))
                }
                if let id = savedConnectionID {
                    next.pendingFinderConfiguration = id
                    if intent == .paused {
                        next.intentRecord = .init(credentialID: id, mountPath: settings.target.path,
                                                  readOnly: settings.readOnly, intent: .paused)
                    }
                }
            }
            if !configuration.mount.mountOnLaunch && settings.mountOnLaunch && intent == .paused { next.intentRecord = nil }
            next.mount = settings
            try commit(next)
            applyMountFields()
            if !settings.reconnectAfterInterruption && !isMounted && intent == .recovering { cancelRecovery() }
            if !settings.reconnectAfterInterruption && finderNeedsRepair {
                stopWatch()
                connectionHealth = .needsAttention
            }
            if !isMounted && intent != .recovering && !finderNeedsRepair { stopWatch() }
            else if reschedule { resumeWatch() }
        } catch {
            applyMountFields()
            settingsFailure = error.localizedDescription
            record(tr("未能保存设置"), error.localizedDescription, .error)
        }
    }

    func mount() {
        guard !nativeFinderBusy else { return }
        perform(tr("正在启用访达位置…")) {
            self.detachFailure = nil
            self.policy.reset()
            do {
                try await self.attachNative(interactive: true)
                self.finderNeedsRepair = false
                self.resolveEvents(.finder)
                if self.authorizationFailureDate == nil { self.connectionHealth = .idle }
            } catch { self.handleFinderFailure(error) }
        }
    }

    private func requireIdleWorkspace() throws {
        guard workspace?.hasWorkPreventingDetach == false else {
            throw CloudFailure(tr("仍有文件传输、校验或备份工作。请先在传输队列核对任务，完成后再试。"))
        }
    }

    func unmount(account: String) {
        guard !nativeFinderBusy, !isBusy, account == savedConnectionID, isMounted else {
            detachFailure = tr("访达位置状态已变化。请核对后重新操作。")
            return
        }
        detachFailure = nil
        perform(tr("正在停用访达位置…")) {
            do {
                try self.requireIdleWorkspace()
                // Revoking the credential may succeed before macOS returns a domain
                // removal error. Recheck actual registration after a partial failure.
                self.nativeConfiguredAccount = nil
                try await NativeProviderHost.disable(account: account)
            } catch {
                self.detachFailure = error.localizedDescription
                if self.nativeConfiguredAccount == nil {
                    do { try await self.syncNativeState(account: account, configure: false) }
                    catch { self.handleFinderFailure(error) }
                }
                throw error
            }
            self.saveIntent(.paused)
            self.policy.reset()
            self.nativeRoot = nil
            self.mountedPath = nil
            self.actualReadOnly = nil
            self.nativeConfiguredAccount = nil
            self.nativeFinderRegistered = false
            self.nativeFinderEnabled = false
            self.finderNeedsRepair = false
            self.nativeFinderSummary = tr("访达位置已停用。")
            self.stopWatch()
            self.connectionHealth = .idle
            self.healthMessage = tr("访达位置已停用。")
            self.record(tr("已停用访达位置"), "", .info)
        }
    }

    func openVolume() { openNativeFinder() }

    func forgetConnection() {
        guard !isBusy, !nativeFinderBusy, let profile = configuration.profile else { return }
        guard !isMounted else {
            record(tr("访达位置仍在使用"), tr("请先停用访达位置，再移除连接。"), .warning)
            return
        }
        perform(tr("正在移除连接…")) { [self] in
            try requireIdleWorkspace()
            try await NativeProviderHost.disable(account: profile.credentialID)
            let previous = configuration
            var next = previous
            next.profile = nil
            next.intentRecord = nil
            next.pendingFinderConfiguration = nil
            try commit(next)
            do {
                try CredentialStore.remove(profile.credentialID)
            } catch let removalError {
                // Keep the existing credential addressable if Keychain denies removal.
                do { try commit(previous) }
                catch {
                    password = ""
                    username = ""
                    endpoint = ConnectionProfile.defaultEndpoint
                    throw CloudFailure(tr("本地连接已移除，钥匙串凭证仍在。请在“钥匙串访问”中按账号查找并移除原条目。"))
                }
                throw removalError
            }
            MountService.forgetTracking(for: profile.endpoint, at: previous.mount.target)
            stopWatch()
            nativeRoot = nil
            nativeConfiguredAccount = nil
            nativeFinderRegistered = false
            nativeFinderEnabled = false
            finderNeedsRepair = false
            directorySummary = tr("尚未检查")
            nativeFinderSummary = tr("启用后，可在访达的「位置」中打开 123云盘。")
            credentials = nil
            connectionHealth = .idle
            authorizationFailureDate = nil
            authorizationAwaitingFinder = nil
            healthMessage = tr("启用访达位置后将定期检查授权目录。")
            endpoint = ConnectionProfile.defaultEndpoint
            username = ""
            password = ""
            lastCheck = nil
            events.removeAll()
            record(tr("已移除本地连接和凭证"), "", .info)
        }
    }

    private func applyMountFields() {
        let settings = configuration.mount
        volumeName = settings.volumeName
        mountDirectory = settings.directory
        readOnly = settings.readOnly
        mountOnLaunch = settings.mountOnLaunch
        reconnectAfterInterruption = settings.reconnectAfterInterruption
        finderCacheHours = settings.finderCacheHours
        healthIntervalSeconds = settings.healthIntervalSeconds
        diskReserveGiB = settings.diskReserveGiB
    }

    func setIssueNotifications(_ enabled: Bool) throws {
        var next = configuration
        next.mount.issueNotifications = enabled
        try commit(next)
    }

    private func requireProfile() throws -> ConnectionProfile {
        guard let profile = configuration.profile else { throw CloudFailure(tr("请先到连接设置中添加 123 云盘账号。")) }
        return profile
    }

    private func commit(_ next: AppConfiguration) throws {
        let data = try JSONEncoder().encode(next)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try data.write(to: file, options: [.atomic])
        configuration = next
    }

    private func perform(_ message: String, _ work: @escaping @MainActor () async throws -> Void) {
        guard !isBusy else { return }
        watch?.cancel()
        isBusy = true
        statusMessage = message
        Task {
            defer { isBusy = false; resumeWatch(soon: connectionHealth == .idle && isMounted) }
            do { try await work() }
            catch {
                lastInspection = nil
                record(tr("操作未完成"), error.localizedDescription, .error)
            }
        }
    }

    private func resolveEvents(_ scope: CloudEvent.Scope) {
        let now = Date()
        for i in events.indices where events[i].scope == scope && events[i].resolvedAt == nil &&
            (events[i].level == .warning || events[i].level == .error) {
            events[i].resolvedAt = now
            if i == 0 { statusMessage = "" }
        }
    }

    // Background events belong in diagnostics, never in the active operation's status line.
    func recordQueueEvent(_ title: String, detail: String, recovered: Bool) {
        events.insert(CloudEvent(title, detail: detail, level: recovered ? .success : .warning, scope: .finder), at: 0)
        if events.count > 80 { events.removeLast(events.count - 80) }
    }

    private func record(_ title: String, _ detail: String, _ level: CloudEvent.Level, scope: CloudEvent.Scope = .action) {
        statusMessage = detail.isEmpty ? title : tr("\(title) · \(detail)")
        events.insert(CloudEvent(title, detail: detail, level: level, scope: scope), at: 0)
        if events.count > 80 { events.removeLast(events.count - 80) }
    }
}
