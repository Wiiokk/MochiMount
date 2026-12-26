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
    private let dock = WindowDockPresence()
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
                        guard let account = cloud.savedConnectionID else { throw CloudFailure(tr("请先连接云盘。")) }
                        let target = try await NativeProviderHost.verificationTarget(account: account, ticket: token)
                        guard account == cloud.savedConnectionID, target.purpose == purpose else { throw CloudFailure(tr("请在访达重新选择文件夹操作。")) }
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
    private enum WindowRequest { case user, automatic }
    private var awaitingMainWindow: WindowRequest?
    private var cancellingForQuit = false
    private var periodic: Task<Void,Never>?
    private var finishRequest: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // AppKit only exposes the initial Apple event during this callback.
        let loginItem = LoginLaunchContext.currentIsLoginItem
        let hideAtLogin = LoginWindowPreference.isEnabled()
        dock.start()
        workspace.installIssueNotifications(openBatch: { [weak self] in self?.show("transfers") }) { [weak self] in self?.show("issues") }
        maintenance = Task {
            // Let startup, authorization, and any pending Finder writes settle
            // before asking macOS to reclaim downloaded copies.
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            while !Task.isCancelled {
                if let id = self.cloud.savedConnectionID, self.cloud.nativeFinderEnabled,
                   !NetworkPolicy.shared.deferBackground, !self.cloud.isBusy {
                    FinderTrashReminders.refresh(self.cloud)
                    if self.cloud.connectionHealth == .healthy, !self.workspace.hasWorkPreventingDetach,
                       self.workspace.finderReadyToExit, self.workspace.safetyChecked, self.workspace.safetyReason == nil {
                        try? await NativeProviderHost.prune(account: id, maxAgeHours: self.cloud.savedFinderCacheHours,
                                                          reserveGiB: self.cloud.savedDiskReserveGiB)
                    }
                }
                if self.cloud.connectionHealth == .healthy, !self.workspace.hasWorkPreventingDetach,
                   !self.cloud.isBusy, !Task.isCancelled {
                    try? await LocalFileCache.shared.prune(reserveGiB: self.cloud.savedDiskReserveGiB)
                    NotificationCenter.default.post(name: .init("KCloudOfflineFilesChanged"), object: nil)
                }
                do { try await Task.sleep(for: .seconds(900)) } catch { return }
            }
        }
        shortcut.install { [weak self] in
            if let self { SearchWindow.show(self.cloud) }
        }
        folderTools.start()
        status.install()
        cloud.start()
        finishRequest = NotificationCenter.default.publisher(for: .init("MochiMountFinishBatch")).sink { [weak self] item in
            guard let self, item.object as? String == "quit", !self.workspace.unsettled.isEmpty else { return }
            self.waitToFinish()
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
        let finderAction = launchedFromFolderAction || !verificationWindows.isEmpty || !pinWindows.isEmpty
        if WindowDockPresence.showWorkspaceAtLaunch(loginItem: loginItem, hideAtLogin: hideAtLogin, finderAction: finderAction) {
            presentMainWindow(loginItem ? .automatic : .user)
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
        if let modal = sender.modalWindow {
            modal.makeKeyAndOrderFront(nil)
            sender.activate()
            return false
        }
        // A status popover is also a visible window. It must not swallow Dock clicks.
        if flag, NSApp.windows.contains(where: {
            ["main", KCloudApp.workspaceWindowID].contains($0.identifier?.rawValue ?? "") && $0.isVisible && !$0.isMiniaturized
        }) { return true }
        show("overview")
        return false
    }

    private var exitWait: Task<Void, Never>?
    private var exitApproved = false
    private func waitToFinish() {
        NetworkPolicy.shared.finishing = true
        let key = cloud.savedConnectionID
        let original = Set(workspace.unsettled.map(\.id))
        exitWait?.cancel()
        exitWait = Task {
            let awake = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled], reason: tr("等待已知传输完成后退出 MochiMount"))
            defer { ProcessInfo.processInfo.endActivity(awake); NetworkPolicy.shared.finishing = false }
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
                let idle = await workspace.confirmFinderIdle()
                guard !Task.isCancelled, NetworkPolicy.shared.finishing, cloud.savedConnectionID == key else { return }
                if workspace.hasWorkPreventingDetach { quiet = 0; continue }
                guard idle, workspace.recordProblem.isEmpty else {
                    show("issues")
                    return
                }
                // A disappeared row, failed transfer or disconnected provider isn't a success.
                let finished = Set(workspace.jobs.filter { $0.state == .succeeded && !$0.needsFileReview }.map(\.id))
                guard workspace.persistenceProblem.isEmpty, workspace.safetyReason == nil,
                      !BackupCenter.shared.overview(for: key).warning,
                      !expected.isEmpty, expected.isSubset(of: finished),
                      expected.isDisjoint(with: workspace.reviewIDs), workspace.finderReadyToExit else {
                    revealTransfersAfterWait()
                    return
                }
                exitApproved = true
                NSApp.terminate(nil)
                return
            }
            revealTransfersAfterWait()
        }
    }

    private func revealTransfersAfterWait() {
        cloud.pendingPage = "transfers"
        presentMainWindow(.automatic)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if cancellingForQuit { return .terminateLater }
        if !workspace.persistenceProblem.isEmpty {
            workspace.attemptSave()
            if !workspace.persistenceProblem.isEmpty {
                let a = NSAlert()
                a.messageText = tr("传输队列尚未保存")
                a.informativeText = workspace.persistenceProblem + tr(" 若立即退出，未保存的任务可能丢失。")
                a.addButton(withTitle: tr("返回检查"))
                a.addButton(withTitle: tr("仍然退出")).hasDestructiveAction = true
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
        alert.messageText = tr("仍有任务正在处理")
        alert.informativeText = tr("已知传输 \(active.count) 项，等待确认 \(waiting) 项，核对中 \(workspace.checkingUploadIDs.count) 项。") +
            (remaining.map { tr("当前最长预计剩余 ") + $0 + tr("。") } ?? "") +
            tr("访达只统计已上报项目。等待退出时保持唤醒，最多一小时。保留退出后，应用上传可在下次启动时恢复，下载可手动继续。")
        if BackupCenter.shared.busy { alert.informativeText += tr(" 备份正在运行，退出会中止本轮未完成的备份。") }
        if DropPreflightPresenter.hasActiveDelivery {
            alert.informativeText += tr(" 直接退出会停止后续投递，并完成已开始的提交。")
        }
        // A translated button title must never determine whether work is discarded.
        enum QuitAction { case stay, preserve, review, wait, cancelManaged }
        var actions = [QuitAction]()
        func add(_ action: QuitAction, _ title: String) -> NSButton {
            actions.append(action)
            return alert.addButton(withTitle: title)
        }
        add(.stay, tr("继续使用")).keyEquivalent = "\r"
        _ = add(.preserve, tr("保留任务并退出"))
        _ = add(.review, tr("查看传输队列"))
        if !active.isEmpty { _ = add(.wait, tr("完成后自动退出")) }
        if workspace.hasManagedWork { add(.cancelManaged, tr("取消应用传输并退出")).hasDestructiveAction = true }
        let choice = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        guard actions.indices.contains(choice) else { return .terminateCancel }
        let action = actions[choice]
        switch action {
        case .stay: return .terminateCancel
        case .wait: waitToFinish(); return .terminateCancel
        case .review: show("transfers"); return .terminateCancel
        case .preserve, .cancelManaged: break
        }
        cancellingForQuit = true
        Task {
            await BackupCenter.shared.stopForQuit()
            async let dropFinished: Void = DropPreflightPresenter.stopForQuit()
            await workspace.prepareManagedForQuit(keepingUploads: action == .preserve)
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

    func applicationWillTerminate(_ notification: Notification) {
        dock.stop()
        periodic?.cancel()
        shortcut.stop()
        exitWait?.cancel()
        maintenance?.cancel()
        folderTools.stop()
        workspace.batchAlerts.stop()
        status.remove()
    }

    func setWindowOpener(_ open: @escaping () -> Void) {
        openMainWindow = open
        if let awaitingMainWindow { presentMainWindow(awaitingMainWindow) }
    }

    private func presentMainWindow(_ request: WindowRequest) {
        guard let openMainWindow else {
            awaitingMainWindow = request
            return
        }
        awaitingMainWindow = nil
        let wasAgent = NSApp.activationPolicy() == .accessory
        dock.prepareForWorkspace()
        openMainWindow()
        if request == .user && wasAgent && !NSApp.isActive {
            // Launch Services doesn't transfer focus on an LSUIElement cold start.
            // Only foreground a deliberate user open, never login or a timer.
            NSApp.activate(ignoringOtherApps: true)
        } else {
            NSApp.activate()
        }
    }

    func show(_ page: String) {
        if page == "folder-activity" { folderTools.mode = 0; folderWindow.present(); return }
        cloud.pendingPage = page
        presentMainWindow(.user)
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
    private lazy var menuUpload = MenuUploadController(cloud: cloud, workspace: workspace)
    private let volumeSummary = NSMenuItem.sectionHeader(title: tr("123云盘"))
    private let finder = NSMenuItem()
    private let health = NSMenuItem()
    private let connection = NSMenuItem()
    private let transfers = NSMenuItem()
    private let issues = NSMenuItem()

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
            default: self.show(page)
            }
        })
        NetworkPolicy.shared.objectWillChange.sink { [weak self] in self?.scheduleUpdate() }.store(in: &observations)
        workspace.$cloudUploadChecks.dropFirst().sink { [weak self] _ in self?.scheduleUpdate() }.store(in: &observations)
        cloud.objectWillChange.sink { [weak self] _ in self?.scheduleUpdate() }.store(in: &observations)
        workspace.$jobs.dropFirst().sink { [weak self] _ in self?.scheduleUpdate() }.store(in: &observations)
        workspace.$syncIssues.dropFirst().sink { [weak self] _ in self?.scheduleUpdate() }.store(in: &observations)
        workspace.$finderQueue.dropFirst().sink { [weak self] _ in self?.scheduleUpdate() }.store(in: &observations)
        workspace.$recordProblem.dropFirst().sink { [weak self] _ in self?.scheduleUpdate() }.store(in: &observations)
        workspace.$persistenceProblem.dropFirst().sink { [weak self] _ in self?.scheduleUpdate() }.store(in: &observations)
        workspace.$finderStatusStale.dropFirst().sink { [weak self] _ in self?.scheduleUpdate() }.store(in: &observations)
        workspace.$safetyChecked.dropFirst().sink { [weak self] _ in self?.scheduleUpdate() }.store(in: &observations)
        workspace.$lastSafetyEnabled.dropFirst().sink { [weak self] _ in self?.scheduleUpdate() }.store(in: &observations)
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
            workspace.refreshFinderActivity(ifStale: true)
            Task { await workspace.checkSafety(ifStale: true) }
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        }
    }

    private func openMenu() {
        guard let button = item?.button else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.minY - 4), in: button)
    }

    func remove() {
        popover.close()
        observations.removeAll()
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
            if !watchMenu.isHidden { refreshWatchMenu() }
            if !menuUpload.menuItem.isHidden { menuUpload.refreshMenu() }
        }
        workspace.refreshFinderActivity(ifStale: true)
    }

    private func prepareMenu() {
        menu.autoenablesItems = false
        menu.delegate = self
        menu.addItem(volumeSummary)
        volumeSummary.isEnabled = false
        add(finder, tr("在访达中打开「123云盘」"), #selector(openFinder))
        finder.image = NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil)
        menu.addItem(menuUpload.menuItem)
        add(NSMenuItem(), tr("我的云盘"), #selector(openOverview))
        add(NSMenuItem(), tr("搜索云盘…"), #selector(openSearch))
        add(transfers, tr("传输队列"), #selector(openTransfers))
        transfers.image = NSImage(systemSymbolName: "arrow.up.arrow.down", accessibilityDescription: nil)
        add(NSMenuItem(), tr("本机存储"), #selector(openStorage))
        add(NSMenuItem(), tr("最近删除"), #selector(openTrash))
        add(watchMenu, tr("文件夹动态"), #selector(openFolderActivity))
        add(issues, tr("同步问题"), #selector(openIssues))
        menu.addItem(.separator())
        menu.addItem(health)
        health.isEnabled = false
        add(connection, tr("连接管理…"), #selector(openConnection))
        add(NSMenuItem(), tr("偏好设置…"), #selector(openSettings))
        menu.addItem(.separator())
        let quit = NSMenuItem()
        add(quit, tr("退出 MochiMount"), #selector(quitApp))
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
        connection.title = cloud.authorizationFailureDate == nil ? tr("连接管理…") : tr("重新连接 123 云盘…")
        let running = workspace.jobs.filter { $0.state == .running }
        let count = running.count
        let privacy = NetworkPolicy.shared.privateMenu
        let queued = workspace.jobs.filter { $0.state == .queued }
        menuUpload.menuItem.isHidden = privacy || !cloud.nativeFinderEnabled || cloud.savedReadOnly
        watchMenu.isHidden = privacy || folderTools.watches.isEmpty
        let problems = workspace.activeIssueCount
        let state: String
        if cloud.nativeFinderEnabled { state = tr("123云盘 · 已启用") }
        else if cloud.nativeFinderRegistered { state = tr("123云盘 · 等待访达启用") }
        else { state = cloud.isConfigured ? tr("123云盘 · 未启用") : tr("123云盘 · 待配置") }
        let payloads = running.filter(\.transfersBytes)
        let uploads = payloads.filter(\.isUpload).count
        let downloads = payloads.count - uploads
        let changes = count - payloads.count
        var title = ""
        if count > 0 {
            let direction = uploads == 0 ? "↓" : (downloads == 0 ? "↑" : "↕")
            if payloads.isEmpty {
                title = tr("同步 \(count)")
            } else if payloads.allSatisfy(\.awaitingReceipt) {
                title = payloads.contains(where: \.readingBack) ? tr("核验") : tr("待确认")
            } else if let progress = workspace.currentProgress, progress.isFinite {
                let percent = min(99, Int((min(1, max(0, progress)) * 100).rounded(.down)))
                title = "\(direction) \(percent)%"
            } else {
                title = "\(direction)\(count)"
            }
        } else if !queued.isEmpty {
            title = tr("等待 \(queued.count)")
        } else if workspace.queueNeedsAttention {
            title = tr("! 检查")
        } else if problems > 0 {
            title = "! \(problems)"
        }
        // Keep the menu-bar anchor steady as the percentage grows or the
        // provider changes from sending to waiting for its receipt.
        if button.title != title {
            button.title = title
            button.imagePosition = title.isEmpty ? .imageOnly : .imageLeft
            item?.length = title.isEmpty ? NSStatusItem.variableLength : 92
        }
        let counts = [uploads > 0 ? tr("\(uploads) 个上传") : nil, downloads > 0 ? tr("\(downloads) 个下载") : nil,
                      changes > 0 ? tr("\(changes) 项文件操作") : nil]
            .compactMap { $0 }.joined(separator: tr("、"))
        var label = count == 0 ? tr("MochiMount · \(state)") : tr("MochiMount · \(counts)进行中 · \(title)")
        if problems > 0 { label += tr(" · \(problems) 项同步问题待处理") }
        if workspace.queueNeedsAttention || workspace.finderQueue.report != nil { label += tr(" · ") + workspace.queueSummary }
        button.toolTip = label
        button.setAccessibilityLabel(label)

        volumeSummary.title = state
        transfers.title = count == 0 ? tr("传输队列") : tr("传输队列（\(count) 项进行中）")
        issues.title = problems == 0 ? tr("同步问题") : tr("同步问题（\(problems) 项）")
        if workspace.queueNeedsAttention { issues.title = tr("同步问题 · 需要检查") }
        issues.image = problems == 0 && !workspace.queueNeedsAttention ? nil : NSImage(systemSymbolName: "exclamationmark.circle", accessibilityDescription: tr("有同步问题"))
        health.isHidden = !cloud.isMounted && cloud.nextRecoveryAt == nil
        health.title = cloud.connectionHealth.title
        finder.title = cloud.nativeFinderEnabled ? tr("在访达中打开「123云盘」") : tr("前往访达完成启用")
        finder.isHidden = !cloud.isMounted
    }

    @objc private func openSearch() { SearchWindow.show(cloud) }
    @objc private func openTrash() { show("trash") }
    @objc private func openStorage() { show("storage") }
    @objc private func openOverview() { show("overview") }
    @objc private func openTransfers() { show("transfers") }
    @objc private func openIssues() { show("issues") }
    private struct WatchedLocation {
        let account: String
        let url: URL
    }

    private func refreshWatchMenu() {
        let submenu = NSMenu(title: tr("文件夹动态"))
        let manage = submenu.addItem(withTitle: tr("查看与管理关注的文件夹…"), action: #selector(openFolderActivity), keyEquivalent: "")
        manage.target = self
        if let account = cloud.savedConnectionID, !folderTools.changes.isEmpty {
            submenu.addItem(.separator())
            for change in folderTools.changes.prefix(5) {
                let label = change.kind + tr(" · ") + change.url.lastPathComponent
                let row = submenu.addItem(withTitle: label, action: #selector(revealWatchedLocation(_:)), keyEquivalent: "")
                row.target = self
                row.representedObject = WatchedLocation(account: account, url: change.kind == tr("移出") ? change.url.deletingLastPathComponent() : change.url)
                row.toolTip = change.date.formatted() + tr(" · 在访达定位")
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
    @objc private func quitApp() { NSApp.terminate(nil) }
}
