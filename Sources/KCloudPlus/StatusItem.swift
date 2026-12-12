import AppKit
import Combine

@MainActor
final class KCloudRuntime: NSObject, NSApplicationDelegate {
    let cloud = CloudModel()
    lazy var workspace = WorkspaceModel(cloud: cloud)
    lazy var folderTools = FolderTools(cloud)
    lazy var folderWindow = FolderToolsWindow(folderTools)
    private var launchedFromFolderAction = false
    lazy var status = CloudStatusItem(cloud: cloud, workspace: workspace, folderTools: folderTools, show: { [weak self] page in
        self?.show(page)
    })
    private var pinWindows: [UUID: FinderPinWindow] = [:]
    private var verificationWindows: [UUID: FinderVerificationWindow] = [:]

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if let ticket = FinderVerificationTarget.ticket(from: url, purpose: "keep-until") {
                if pinWindows[ticket] == nil {
                    pinWindows[ticket] = FinderPinWindow(cloud: cloud, ticket: ticket) { [weak self] in
                        self?.pinWindows.removeValue(forKey: ticket)
                    }
                }
                continue
            }
            if let purpose = url.host, ["watchfolder", "scanfolder"].contains(purpose),
               let token = FinderVerificationTarget.ticket(from: url, purpose: purpose) {
                launchedFromFolderAction = true
                folderWindow.present()
                Task {
                    do {
                        guard let account = cloud.savedConnectionID else { throw CloudFailure("请先连接云盘。") }
                        let target = try await NativeProviderHost.verificationTarget(account: account, ticket: token)
                        guard account == cloud.savedConnectionID, target.purpose == purpose else { throw CloudFailure("请在访达重新选择文件夹操作。") }
                        if purpose == "watchfolder" { try await folderTools.addWatch(target.remote) }
                        else { folderTools.count(target.remote) }
                    } catch { folderTools.showError(error) }
                }
                continue
            }
            guard let ticket = FinderVerificationTarget.ticket(from: url), verificationWindows[ticket] == nil else { continue }
            verificationWindows[ticket] = FinderVerificationWindow(cloud: cloud, workspace: workspace, ticket: ticket) { [weak self] in
                self?.verificationWindows.removeValue(forKey: ticket)
            }
        }
    }

    private var maintenance: Task<Void, Never>?
    private var openMainWindow: (() -> Void)?
    private var awaitingMainWindow = false
    private var cancellingForQuit = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // AppKit only exposes the initial Apple event during this callback.
        let quietLogin = LoginLaunchContext.currentIsLoginItem && LoginWindowPreference.isEnabled()
        workspace.installIssueNotifications(openBatch: { [weak self] in self?.show("transfers") }) { [weak self] in self?.show("issues") }
        maintenance = Task {
            while !Task.isCancelled {
                do {
                    if let id = self.cloud.savedConnectionID {
                        try? await NativeProviderHost.prune(account: id, maxAgeHours: self.cloud.savedFinderCacheHours,
                                                            reserveGiB: self.cloud.savedDiskReserveGiB)
                    }
                    try await LocalFileCache.shared.prune(reserveGiB: self.cloud.savedDiskReserveGiB)
                    NotificationCenter.default.post(name: .init("KCloudOfflineFilesChanged"), object: nil)
                    try await Task.sleep(for: .seconds(900))
                } catch is CancellationError { break }
                catch { try? await Task.sleep(for: .seconds(900)) }
            }
        }
        folderTools.start()
        status.install()
        cloud.start()
        // AppKit can deliver the Finder URL before didFinishLaunching. Keep its result window in front.
        if !quietLogin && !launchedFromFolderAction && verificationWindows.isEmpty && pinWindows.isEmpty {
            presentMainWindow()
        } else if #unavailable(macOS 15.0) {
            // Sonoma can restore a window saved by an older release before didFinishLaunching.
            for window in NSApp.windows where ["main", KCloudApp.workspaceWindowID].contains(window.identifier?.rawValue ?? "") {
                window.orderOut(nil)
            }
        }
    }

    // On Sonoma the window scene has no defaultLaunchBehavior modifier. The launch
    // delegate presents the main window for explicit opens on all supported versions.
    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag else { return true }
        show("overview")
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if cancellingForQuit { return .terminateLater }
        guard workspace.hasManagedWork else {
            guard DropPreflightPresenter.hasActiveDelivery else { return .terminateNow }
            cancellingForQuit = true
            Task {
                await DropPreflightPresenter.stopForQuit()
                sender.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
        let alert = NSAlert()
        alert.messageText = "还有 MochiMount 传输正在处理"
        alert.informativeText = "保留任务后，上传可在下次启动时恢复，暂停的下载可在传输队列中继续。"
        if DropPreflightPresenter.hasActiveDelivery {
            alert.informativeText += " 投递窗口将停止后续文件，并完成已开始的提交。"
        }
        alert.addButton(withTitle: "继续传输").keyEquivalent = "\r"
        alert.addButton(withTitle: "保留任务并退出")
        alert.addButton(withTitle: "取消传输并退出").hasDestructiveAction = true
        let choice = alert.runModal()
        guard choice == .alertSecondButtonReturn || choice == .alertThirdButtonReturn else { return .terminateCancel }
        cancellingForQuit = true
        Task {
            async let dropFinished: Void = DropPreflightPresenter.stopForQuit()
            await workspace.prepareManagedForQuit(keepingUploads: choice == .alertSecondButtonReturn)
            await dropFinished
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) { maintenance?.cancel(); folderTools.stop(); workspace.batchAlerts.stop(); status.remove() }

    func setWindowOpener(_ open: @escaping () -> Void) {
        openMainWindow = open
        if awaitingMainWindow { presentMainWindow() }
    }

    private func presentMainWindow() {
        guard let openMainWindow else {
            awaitingMainWindow = true
            return
        }
        awaitingMainWindow = false
        openMainWindow()
    }

    func show(_ page: String) {
        if page == "folder-activity" { folderTools.mode = 0; folderWindow.present(); return }
        cloud.pendingPage = page
        presentMainWindow()
        NSApp.activate()
    }
}

@MainActor
final class CloudStatusItem: NSObject, NSMenuDelegate {
    private let cloud: CloudModel
    private let workspace: WorkspaceModel
    private let folderTools: FolderTools
    private let watchMenu = NSMenuItem()
    private let show: (String) -> Void
    private(set) var item: NSStatusItem?
    private var observations = Set<AnyCancellable>()
    private var updateScheduled = false
    private let menu = NSMenu(title: "MochiMount")
    private lazy var dropTray = DropTrayController(cloud: cloud, workspace: workspace)
    private let volumeSummary = NSMenuItem.sectionHeader(title: "123云盘")
    private let files = NSMenuItem()
    private let finder = NSMenuItem()
    private let mount = NSMenuItem()
    private let health = NSMenuItem()
    private let connection = NSMenuItem()
    private let transfers = NSMenuItem()
    private let issues = NSMenuItem()
    private let uploadBatch = NSMenuItem()
    private let trashMenu = FinderTrashMenu()
    private let offline = FinderOfflineMenu()
    private let extraCount = NSMenuItem()
    private let activeRows = (0..<3).map { _ in NSMenuItem() }

    init(cloud: CloudModel, workspace: WorkspaceModel, folderTools: FolderTools, show: @escaping (String) -> Void) {
        self.cloud = cloud
        self.workspace = workspace
        self.folderTools = folderTools
        self.show = show
        super.init()
        prepareMenu()
    }

    func install() {
        guard item == nil else { return }
        let created = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        created.autosaveName = "KCloudPlusStatus"
        item = created
        if let button = created.button {
            let template = Bundle.main.url(forResource: "MochiMenuTemplate", withExtension: "pdf")
                .flatMap { NSImage(contentsOf: $0) }
            template?.size = NSSize(width: 19, height: 15)
            let fallback = NSImage(systemSymbolName: "plus.icloud.fill", accessibilityDescription: "MochiMount")?
                .withSymbolConfiguration(.init(pointSize: 14, weight: .semibold))
            let logo = template ?? fallback
            logo?.isTemplate = true
            logo?.accessibilityDescription = "MochiMount"
            button.image = logo
            button.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
            dropTray.install(on: button)
        }
        created.menu = menu
        cloud.objectWillChange.sink { [weak self] _ in self?.scheduleUpdate() }.store(in: &observations)
        workspace.$jobs.dropFirst().sink { [weak self] _ in self?.scheduleUpdate() }.store(in: &observations)
        workspace.$syncIssues.dropFirst().sink { [weak self] _ in self?.scheduleUpdate() }.store(in: &observations)
        workspace.$uploadBatches.dropFirst().sink { [weak self] _ in self?.scheduleUpdate() }.store(in: &observations)
        workspace.$recentUploads.sink { [weak self] uploads in self?.dropTray.acknowledge(uploads) }.store(in: &observations)
        render()
    }

    func remove() {
        offline.close()
        observations.removeAll()
        dropTray.dismiss()
        guard let item else { return }
        NSStatusBar.system.removeStatusItem(item)
        self.item = nil
    }

    // Published values change after objectWillChange. Common run-loop modes also
    // update progress while AppKit tracks an open status menu.
    private func scheduleUpdate() {
        guard !updateScheduled else { return }
        updateScheduled = true
        RunLoop.main.perform(inModes: [.common, .eventTracking]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.updateScheduled = false
                self.render()
            }
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) { render() }
    func menuWillOpen(_ menu: NSMenu) {
        trashMenu.refresh(cloud)
        offline.open(cloud)
        dropTray.refreshMenu()
        workspace.refreshFinderActivity()
    }

    func menuDidClose(_ menu: NSMenu) { offline.close() }

    private func prepareMenu() {
        menu.autoenablesItems = false
        menu.delegate = self
        menu.addItem(volumeSummary)
        volumeSummary.isEnabled = false
        add(finder, "在访达中打开「123云盘」", #selector(openFinder))
        finder.image = NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil)
        menu.addItem(dropTray.menuItem)
        add(NSMenuItem(), "我的云盘", #selector(openOverview))
        add(transfers, "传输队列", #selector(openTransfers))
        transfers.image = NSImage(systemSymbolName: "arrow.up.arrow.down", accessibilityDescription: nil)
        for row in activeRows + [extraCount] {
            menu.addItem(row)
            row.isEnabled = false
            row.indentationLevel = 1
        }
        add(offline.item, "文件夹离线状态", #selector(openStorage))
        add(watchMenu, "文件夹动态", #selector(openFolderActivity))
        menu.addItem(trashMenu.item)
        add(NSMenuItem(), "最近删除…", #selector(openTrash))
        add(issues, "同步问题", #selector(openIssues))
        add(uploadBatch, "上传批次", #selector(openUploadBatch))
        uploadBatch.image = NSImage(systemSymbolName: "tray.full", accessibilityDescription: nil)
        menu.addItem(.separator())
        menu.addItem(health)
        health.isEnabled = false
        add(files, "应用文件浏览器", #selector(openFiles))
        add(mount, "启用访达位置", #selector(toggleMount))
        add(connection, "连接管理…", #selector(openConnection))
        add(NSMenuItem(), "偏好设置…", #selector(openSettings))
        menu.addItem(.separator())
        let quit = NSMenuItem()
        add(quit, "退出 MochiMount", #selector(quitApp))
        quit.keyEquivalent = "q"
        quit.keyEquivalentModifierMask = .command
    }

    private func add(_ menuItem: NSMenuItem, _ title: String, _ action: Selector) {
        menuItem.title = title
        menuItem.target = self
        menuItem.action = action
        menu.addItem(menuItem)
    }

    private func render() {
        guard let button = item?.button else { return }
        connection.title = cloud.authorizationFailureDate == nil ? "连接管理…" : "重新连接 123 云盘…"
        offline.configure(cloud)
        let running = workspace.jobs.filter { $0.state == .running }
        let count = running.count
        let problems = workspace.syncIssues.count
        let batch = workspace.uploadBatches.first
        uploadBatch.isHidden = batch == nil
        if let batch {
            uploadBatch.title = "最近上传 · \(batch.items.count) 项"
            if batch.needsAttentionCount > 0 { uploadBatch.title += "（\(batch.needsAttentionCount) 项待处理）" }
            uploadBatch.toolTip = batch.summary
        }
        let state: String
        if cloud.nativeFinderEnabled { state = "123云盘 · 已启用" }
        else if cloud.nativeFinderRegistered { state = "123云盘 · 等待访达启用" }
        else { state = cloud.isConfigured ? "123云盘 · 未启用" : "123云盘 · 待配置" }
        let uploads = running.filter(\.isUpload).count
        let downloads = count - uploads
        var title = ""
        if count > 0 {
            let direction = uploads == 0 ? "↓" : (downloads == 0 ? "↑" : "↕")
            if let progress = workspace.currentProgress, progress.isFinite {
                let percent = Int((min(1, max(0, progress)) * 100).rounded(.down))
                title = "\(direction) \(percent)%"
            } else {
                title = "\(direction)\(count)"
            }
        } else if problems > 0 {
            title = "! \(problems)"
        }
        button.title = title
        button.imagePosition = title.isEmpty ? .imageOnly : .imageLeft
        let counts = [uploads > 0 ? "\(uploads) 个上传" : nil, downloads > 0 ? "\(downloads) 个下载" : nil]
            .compactMap { $0 }.joined(separator: "、")
        var label = count == 0 ? "MochiMount · \(state)" : "MochiMount · \(counts)进行中 · \(title)"
        if problems > 0 { label += " · \(problems) 项同步问题待处理" }
        button.toolTip = label
        button.setAccessibilityLabel(label)

        volumeSummary.title = state
        files.isEnabled = cloud.isConfigured
        transfers.title = count == 0 ? "传输队列" : "传输队列（\(count) 项进行中）"
        issues.title = problems == 0 ? "同步问题" : "同步问题（\(problems) 项）"
        issues.image = problems == 0 ? nil : NSImage(systemSymbolName: "exclamationmark.circle", accessibilityDescription: "有同步问题")
        let rows = count > 0 ? running : Array(workspace.jobs.filter { $0.state != .queued }.prefix(1))
        for (index, row) in activeRows.enumerated() {
            row.isHidden = index >= rows.count
            guard index < rows.count else { continue }
            let job = rows[index]
            let name = job.name.components(separatedBy: .controlCharacters).joined(separator: " ")
            let compact = name.count > 38 ? String(name.prefix(25)) + "…" + String(name.suffix(10)) : name
            let operation = job.isUpload ? "上传" : "下载"
            let detail: String
            switch job.state {
            case .running: detail = job.isUpload ? "已发送" : "已接收"
            case .succeeded: detail = job.reviewTitle ?? workspace.uploadStatus(for: job)?.title ?? (operation + "完成")
            case .failed: detail = operation + "失败"
            case .cancelled: detail = operation + "已取消"
            case .queued: detail = "等待" + operation
            case .paused: detail = operation + "已暂停"
            }
            let done = WorkspaceFormat.bytes(job.bytesDone)
            let total = job.state == .running ? job.totalBytes.map { " / " + WorkspaceFormat.bytes($0) } ?? "" : ""
            row.title = "\(job.isUpload ? "↑" : "↓") \(compact) · \(detail) \(done)\(total)"
            if let speed = job.speedBytesPerSecond, speed.isFinite, speed > 0, speed < Double(Int64.max) {
                let bytes = speed < 1 ? "<1 字节" : WorkspaceFormat.bytes(Int64(speed))
                row.title += " · " + bytes + "/秒"
            }
            row.toolTip = job.message.isEmpty ? name : name + "\n" + job.message
        }
        extraCount.isHidden = count <= activeRows.count
        if !extraCount.isHidden { extraCount.title = "另有 \(count - activeRows.count) 项，见传输队列" }
        health.isHidden = !cloud.isMounted && cloud.nextRecoveryAt == nil
        health.title = cloud.connectionHealth.title
        finder.title = cloud.nativeFinderEnabled ? "在访达中打开「123云盘」" : "前往访达完成启用"
        finder.isHidden = !cloud.isMounted
        mount.isHidden = !cloud.isConfigured && !cloud.isMounted
        mount.isEnabled = !cloud.isBusy
        mount.title = cloud.isMounted ? "停用访达位置…" : "启用访达位置"
    }

    @objc private func openTrash() { show("trash") }
    @objc private func openStorage() { show("storage") }
    @objc private func openOverview() { show("overview") }
    @objc private func openUploadBatch() {
        workspace.requestedUploadBatchID = workspace.uploadBatches.first?.id
        show("transfers")
    }
    @objc private func openFiles() { show("files") }
    @objc private func openTransfers() { show("transfers") }
    @objc private func openIssues() { show("issues") }
    private struct WatchedLocation {
        let account: String
        let url: URL
    }

    private func refreshWatchMenu() {
        let submenu = NSMenu(title: "文件夹动态")
        let manage = submenu.addItem(withTitle: "查看与管理关注的文件夹…", action: #selector(openFolderActivity), keyEquivalent: "")
        manage.target = self
        if let account = cloud.savedConnectionID, !folderTools.changes.isEmpty {
            submenu.addItem(.separator())
            for change in folderTools.changes.prefix(5) {
                let label = change.kind + " · " + change.url.lastPathComponent
                let row = submenu.addItem(withTitle: label, action: #selector(revealWatchedLocation(_:)), keyEquivalent: "")
                row.target = self
                row.representedObject = WatchedLocation(account: account, url: change.kind == "移出" ? change.url.deletingLastPathComponent() : change.url)
                row.toolTip = change.date.formatted() + " · 在访达定位"
            }
        }
        watchMenu.submenu = submenu
    }

    @objc private func revealWatchedLocation(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? WatchedLocation, target.account == cloud.savedConnectionID else { return }
        folderTools.reveal(target.url)
    }
    @objc private func openFolderActivity() { show("folder-activity") }
    @objc private func openConnection() { show("connection") }
    @objc private func openSettings() { show("advanced") }
    @objc private func openFinder() { cloud.openVolume() }
    @objc private func toggleMount() {
        guard cloud.isMounted else { cloud.mount(); return }
        let alert = NSAlert()
        alert.messageText = "停用访达位置？"
        alert.informativeText = "macOS 将从访达移除「123云盘」。请先完成正在进行的文件传输。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "停用位置")
        if alert.runModal() == .alertSecondButtonReturn { cloud.unmount() }
    }
    @objc private func quitApp() { NSApp.terminate(nil) }
}
