import AppKit
import Combine
import SwiftUI

@MainActor
final class KCloudRuntime: NSObject, NSApplicationDelegate {
    let cloud = CloudModel()
    lazy var workspace = WorkspaceModel(cloud: cloud)
    lazy var folderTools = FolderTools(cloud)
    lazy var folderWindow = FolderToolsWindow(folderTools)
    private let shortcut = SearchShortcut()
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
            if let token = FinderVerificationTarget.ticket(from: url, purpose: "fileinfo") {
                launchedFromFolderAction = true
                FinderInspector.show(cloud: cloud, workspace: workspace, ticket: token)
                continue
            }
            if let token = FinderVerificationTarget.ticket(from: url, purpose: "copypath") {
                launchedFromFolderAction = true
                Task {
                    do {
                        guard let account = cloud.savedConnectionID, let endpoint = cloud.savedProfile?.endpoint else { return }
                        let target = try await NativeProviderHost.verificationTarget(account: account, ticket: token)
                        guard account == cloud.savedConnectionID, target.purpose == "copypath" else { throw FileCacheError.remoteChanged }
                        let parts = try BrowserSafety.relative(target.remote, endpoint: endpoint)
                        let row = IndexHit(parts: parts, directory: false, size: nil, modified: nil)
                        guard row.visible else { throw FileCacheError.unsafe }
                        QuickSearch.copy(row)
                    } catch { NSAlert(error: error).runModal() }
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
    private var periodic: Task<Void,Never>?
    private var finishRequest: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // AppKit only exposes the initial Apple event during this callback.
        let quietLogin = LoginLaunchContext.currentIsLoginItem && LoginWindowPreference.isEnabled()
        workspace.installIssueNotifications(openBatch: { [weak self] in self?.show("transfers") }) { [weak self] in self?.show("issues") }
        maintenance = Task {
            while !Task.isCancelled {
                do {
                    if let id = self.cloud.savedConnectionID, !NetworkPolicy.shared.deferBackground {
                        FinderTrashReminders.refresh(self.cloud)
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
        shortcut.install { [weak self] in
            if let self { SearchWindow.show(self.cloud) }
        }
        folderTools.start()
        status.install()
        cloud.start()
        finishRequest = NotificationCenter.default.publisher(for: .init("MochiMountFinishBatch")).sink { [weak self] item in
            guard let self, !self.workspace.unsettled.isEmpty else { return }
            self.waitToFinish(sleep: item.object as? String == "sleep")
        }
        DeliveryDesk.resumePending(workspace)
        periodic = Task { [weak self] in
            while !Task.isCancelled {
                if let self, !self.cancellingForQuit {
                    BackupCenter.shared.tick(self.workspace)
                    await self.workspace.checkSafety()
                }
                try? await Task.sleep(for: .seconds(60))
            }
        }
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

    private var exitWait: Task<Void, Never>?
    private var exitApproved = false
    private func waitToFinish(sleep: Bool = false) {
        NetworkPolicy.shared.finishing = true
        let key = cloud.savedConnectionID
        let original = Set(workspace.unsettled.map(\.id))
        exitWait?.cancel()
        exitWait = Task {
            let awake = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled], reason: "等待已知传输完成后退出 MochiMount")
            var ended = false
            defer { if !ended { ProcessInfo.processInfo.endActivity(awake) }; NetworkPolicy.shared.finishing = false }
            var quiet = 0
            var expected = original
            for _ in 0..<3600 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, NetworkPolicy.shared.finishing, cloud.savedConnectionID == key else { return }
                let active = workspace.unsettled
                expected.formUnion(active.map(\.id))
                if workspace.preparingSnapshot || BackupCenter.shared.busy || !active.isEmpty || DropPreflightPresenter.hasActiveDelivery || !workspace.checkingUploadIDs.isEmpty {
                    quiet = 0
                    continue
                }
                quiet += 1
                if quiet == 1 { workspace.refreshFinderActivity() }
                guard quiet >= 6 else { continue }
                // A disappeared row, failed transfer or disconnected provider isn't a success.
                let finished = Set(workspace.jobs.filter { $0.state == .succeeded && !$0.needsFileReview }.map(\.id))
                guard workspace.persistenceProblem.isEmpty, workspace.safetyReason == nil,
                      !BackupCenter.shared.overview(for: key).warning,
                      !expected.isEmpty, expected.isSubset(of: finished),
                      expected.isDisjoint(with: workspace.reviewIDs), workspace.finderReadyToExit else {
                    show("transfers")
                    return
                }
                if sleep {
                    ProcessInfo.processInfo.endActivity(awake)
                    ended = true
                    AfterTransfer.sleep()
                    return
                }
                exitApproved = true
                NSApp.terminate(nil)
                return
            }
            show("transfers")
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if cancellingForQuit { return .terminateLater }
        if !workspace.persistenceProblem.isEmpty {
            workspace.attemptSave()
            if !workspace.persistenceProblem.isEmpty {
                let a = NSAlert()
                a.messageText = "传输队列尚未保存"
                a.informativeText = workspace.persistenceProblem + " 若立即退出，未保存的任务可能丢失。"
                a.addButton(withTitle: "返回检查")
                a.addButton(withTitle: "仍然退出").hasDestructiveAction = true
                if a.runModal() != .alertSecondButtonReturn { show("transfers"); return .terminateCancel }
                return .terminateNow
            }
        }
        if workspace.preparingSnapshot {
            show("transfers")
            return .terminateCancel
        }
        if exitApproved || (!BackupCenter.shared.busy && !workspace.hasManagedWork && workspace.unsettled.isEmpty && !DropPreflightPresenter.hasActiveDelivery && workspace.checkingUploadIDs.isEmpty) { return .terminateNow }
        NetworkPolicy.shared.finishing = false
        let alert = NSAlert()
        let active = workspace.unsettled
        let waiting = active.filter(\.awaitingReceipt).count
        let remaining = active.compactMap(\.estimatedSecondsRemaining).max().flatMap(TransferReadout.eta)
        alert.messageText = "仍有任务正在处理"
        alert.informativeText = "已知传输 \(active.count) 项，等待确认 \(waiting) 项，核对中 \(workspace.checkingUploadIDs.count) 项。" +
            (remaining.map { "当前最长预计剩余 " + $0 + "。" } ?? "") +
            "访达只统计已上报项目。等待退出时保持唤醒，最多一小时。保留退出后，应用上传可在下次启动时恢复，下载可手动继续。"
        if BackupCenter.shared.busy { alert.informativeText += " 备份正在运行，退出会中止本轮未完成的备份。" }
        if DropPreflightPresenter.hasActiveDelivery {
            alert.informativeText += " 直接退出会停止后续投递，并完成已开始的提交。"
        }
        alert.addButton(withTitle: "继续使用").keyEquivalent = "\r"
        alert.addButton(withTitle: "保留任务并退出")
        alert.addButton(withTitle: "查看传输队列")
        if !active.isEmpty { alert.addButton(withTitle: "完成后自动退出") }
        if workspace.hasManagedWork { alert.addButton(withTitle: "取消应用传输并退出").hasDestructiveAction = true }
        let choice = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        guard alert.buttons.indices.contains(choice) else { return .terminateCancel }
        let name = alert.buttons[choice].title
        if name == "完成后自动退出" { waitToFinish(); return .terminateCancel }
        if name == "查看传输队列" { show("transfers"); return .terminateCancel }
        guard name == "保留任务并退出" || name == "取消应用传输并退出" else { return .terminateCancel }
        cancellingForQuit = true
        Task {
            await BackupCenter.shared.stopForQuit()
            async let dropFinished: Void = DropPreflightPresenter.stopForQuit()
            await workspace.prepareManagedForQuit(keepingUploads: name == "保留任务并退出")
            await dropFinished
            let safe = workspace.persistenceProblem.isEmpty
            if !safe {
                cancellingForQuit = false
                workspace.cancelQuit()
                BackupCenter.shared.cancelQuit()
                show("transfers")
            }
            sender.reply(toApplicationShouldTerminate: safe)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) { periodic?.cancel(); shortcut.stop(); exitWait?.cancel(); maintenance?.cancel(); folderTools.stop(); workspace.batchAlerts.stop(); status.remove() }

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
    private let popover = NSPopover()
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
        created.button?.target = self
        created.button?.action = #selector(toggleStatus(_:))
        created.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        popover.behavior = .transient
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        popover.contentViewController = NSHostingController(rootView: StatusPanel(cloud: cloud, workspace: workspace) { [weak self] page in
            guard let self else { return }
            self.popover.performClose(nil)
            switch page {
            case "menu": self.openMenu()
            case "finder": self.openFinder()
            case "search": SearchWindow.show(self.cloud)
            case "delivery": DeliveryDesk.show(workspace: self.workspace)
            default: self.show(page)
            }
        })
        NetworkPolicy.shared.objectWillChange.sink { [weak self] in self?.scheduleUpdate() }.store(in: &observations)
        workspace.$cloudUploadChecks.dropFirst().sink { [weak self] _ in self?.scheduleUpdate() }.store(in: &observations)
        cloud.objectWillChange.sink { [weak self] _ in self?.scheduleUpdate() }.store(in: &observations)
        workspace.$jobs.dropFirst().sink { [weak self] _ in self?.scheduleUpdate() }.store(in: &observations)
        workspace.$syncIssues.dropFirst().sink { [weak self] _ in self?.scheduleUpdate() }.store(in: &observations)
        workspace.$uploadBatches.dropFirst().sink { [weak self] _ in self?.scheduleUpdate() }.store(in: &observations)
        workspace.$recentUploads.sink { [weak self] uploads in self?.dropTray.acknowledge(uploads) }.store(in: &observations)
        render()
    }

    @objc private func toggleStatus(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            popover.performClose(nil)
            openMenu()
        } else if popover.isShown {
            popover.performClose(nil)
        } else {
            workspace.refreshFinderActivity()
            Task { await workspace.checkSafety() }
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        }
    }

    private func openMenu() {
        guard let button = item?.button else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.minY - 4), in: button)
    }

    func remove() {
        popover.close()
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
        if !NetworkPolicy.shared.privateMenu {
            refreshWatchMenu()
            trashMenu.refresh(cloud)
            offline.open(cloud)
            dropTray.refreshMenu()
        }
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
        add(NSMenuItem(), "搜索云盘…", #selector(openSearch))
        add(NSMenuItem(), "整包核对…", #selector(openDelivery))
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
        let privacy = NetworkPolicy.shared.privateMenu
        let queued = workspace.jobs.filter { $0.state == .queued }
        for action in [dropTray.menuItem, watchMenu, trashMenu.item] { action.isHidden = privacy }
        offline.item.isHidden = privacy || !cloud.nativeFinderEnabled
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
            if running.allSatisfy(\.awaitingReceipt) {
                title = running.contains { $0.stage.contains("回读") } ? "核验" : "待确认"
            } else if let progress = workspace.currentProgress, progress.isFinite {
                let percent = min(99, Int((min(1, max(0, progress)) * 100).rounded(.down)))
                title = "\(direction) \(percent)%"
            } else {
                title = "\(direction)\(count)"
            }
        } else if !queued.isEmpty {
            title = "等待 \(queued.count)"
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
        let rows = count + queued.count > 0 ? running + queued : Array(workspace.jobs.prefix(1))
        for (index, row) in activeRows.enumerated() {
            row.isHidden = index >= rows.count
            guard index < rows.count else { continue }
            let job = rows[index]
            let name = job.name.components(separatedBy: .controlCharacters).joined(separator: " ")
            let compact = name.count > 38 ? String(name.prefix(25)) + "…" + String(name.suffix(10)) : name
            let operation = job.isUpload ? "上传" : "下载"
            let detail: String
            switch job.state {
            case .running: detail = job.stage
            case .succeeded: detail = job.reviewTitle ?? workspace.uploadStatus(for: job)?.title ?? (operation + "完成")
            case .failed: detail = operation + "失败"
            case .cancelled: detail = operation + "已取消"
            case .queued: detail = NetworkPolicy.shared.online ? job.stage : "等待网络"
            case .paused: detail = operation + "已暂停"
            }
            let done = WorkspaceFormat.bytes(job.bytesDone)
            let total = job.state == .running ? job.totalBytes.map { " / " + WorkspaceFormat.bytes($0) } ?? "" : ""
            row.title = "\(job.isUpload ? "↑" : "↓") \(privacy ? operation : compact) · \(detail) \(done)\(total)"
            if let speed = job.speedBytesPerSecond, speed.isFinite, speed > 0, speed < Double(Int64.max) {
                let bytes = speed < 1 ? "<1 字节" : WorkspaceFormat.bytes(Int64(speed))
                row.title += " · " + bytes + "/秒"
            }
            row.toolTip = privacy ? nil : (job.message.isEmpty ? name : name + "\n" + job.message)
        }
        extraCount.isHidden = count + queued.count <= activeRows.count
        if !extraCount.isHidden { extraCount.title = "另有 \(count + queued.count - activeRows.count) 项，见传输队列" }
        health.isHidden = !cloud.isMounted && cloud.nextRecoveryAt == nil
        health.title = cloud.connectionHealth.title
        finder.title = cloud.nativeFinderEnabled ? "在访达中打开「123云盘」" : "前往访达完成启用"
        finder.isHidden = !cloud.isMounted
        mount.isHidden = !cloud.isConfigured && !cloud.isMounted
        mount.isEnabled = !cloud.isBusy
        mount.title = cloud.isMounted ? "停用访达位置…" : "启用访达位置"
    }

    @objc private func openSearch() { SearchWindow.show(cloud) }
    @objc private func openDelivery() { DeliveryDesk.show(workspace: workspace) }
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
