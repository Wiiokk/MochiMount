import AppKit
import Combine

@MainActor
final class KCloudRuntime: NSObject, NSApplicationDelegate {
    let cloud = CloudModel()
    lazy var workspace = WorkspaceModel(cloud: cloud)
    lazy var status = CloudStatusItem(cloud: cloud, workspace: workspace, show: { [weak self] page in
        self?.show(page)
    })
    private var maintenance: Task<Void, Never>?
    private var openMainWindow: (() -> Void)?
    private var cancellingForQuit = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        maintenance = Task {
            while !Task.isCancelled {
                do {
                    if let id = self.cloud.savedConnectionID {
                        try? await NativeProviderHost.prune(account: id, maxAgeHours: self.cloud.savedFinderCacheHours)
                    }
                    try await LocalFileCache.shared.prune()
                    NotificationCenter.default.post(name: .init("KCloudOfflineFilesChanged"), object: nil)
                    try await Task.sleep(for: .seconds(900))
                } catch is CancellationError { break }
                catch { try? await Task.sleep(for: .seconds(900)) }
            }
        }
        status.install()
        cloud.start()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag, openMainWindow != nil else { return true }
        show("overview")
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if cancellingForQuit { return .terminateLater }
        guard workspace.hasManagedWork else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "还有 MochiMount 上传正在处理"
        alert.informativeText = "退出前可以继续上传，或取消应用队列中的任务并等待临时文件清理。"
        alert.addButton(withTitle: "继续上传").keyEquivalent = "\r"
        alert.addButton(withTitle: "取消上传并退出").hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        cancellingForQuit = true
        Task {
            await workspace.cancelManagedForQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) { maintenance?.cancel(); status.remove() }

    func setWindowOpener(_ open: @escaping () -> Void) {
        openMainWindow = open
    }

    func show(_ page: String) {
        cloud.pendingPage = page
        openMainWindow?()
        NSApp.activate()
    }
}

@MainActor
final class CloudStatusItem: NSObject, NSMenuDelegate {
    private let cloud: CloudModel
    private let workspace: WorkspaceModel
    private let show: (String) -> Void
    private(set) var item: NSStatusItem?
    private var observations = Set<AnyCancellable>()
    private var updateScheduled = false
    private let menu = NSMenu(title: "MochiMount")
    private let volumeSummary = NSMenuItem()
    private let files = NSMenuItem()
    private let finder = NSMenuItem()
    private let mount = NSMenuItem()
    private let health = NSMenuItem()
    private let transfers = NSMenuItem()
    private let extraCount = NSMenuItem()
    private let activeRows = (0..<3).map { _ in NSMenuItem() }

    init(cloud: CloudModel, workspace: WorkspaceModel, show: @escaping (String) -> Void) {
        self.cloud = cloud
        self.workspace = workspace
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
        created.menu = menu
        cloud.objectWillChange.sink { [weak self] _ in self?.scheduleUpdate() }.store(in: &observations)
        workspace.$jobs.dropFirst().sink { [weak self] _ in self?.scheduleUpdate() }.store(in: &observations)
        render()
    }

    func remove() {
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
    func menuWillOpen(_ menu: NSMenu) { workspace.refreshFinderActivity() }

    private func prepareMenu() {
        menu.autoenablesItems = false
        menu.delegate = self
        menu.addItem(volumeSummary)
        volumeSummary.isEnabled = false
        menu.addItem(.separator())
        add(finder, "在访达中打开「123云盘」", #selector(openFinder))
        add(NSMenuItem(), "我的云盘", #selector(openOverview))
        add(transfers, "传输队列", #selector(openTransfers))
        for row in activeRows + [extraCount] {
            menu.addItem(row)
            row.isEnabled = false
            row.indentationLevel = 1
        }
        menu.addItem(.separator())
        menu.addItem(health)
        health.isEnabled = false
        add(files, "应用文件浏览器", #selector(openFiles))
        add(mount, "启用访达位置", #selector(toggleMount))
        add(NSMenuItem(), "连接设置…", #selector(openSettings))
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
        let running = workspace.jobs.filter { $0.state == .running }
        let count = running.count
        let state: String
        if cloud.nativeFinderEnabled { state = "123云盘 · 已启用" }
        else if cloud.nativeFinderRegistered { state = "123云盘 · 等待访达启用" }
        else { state = cloud.isConfigured ? "123云盘 · 未启用" : "123云盘 · 待配置" }
        let title: String
        if count == 0 {
            title = ""
        } else if let progress = workspace.currentProgress, progress.isFinite {
            let percent = Int((min(1, max(0, progress)) * 100).rounded(.down))
            title = count == 1 ? "\(percent)%" : "\(percent)% ↑\(count)"
        } else {
            title = "↑\(count)"
        }
        button.title = title
        button.imagePosition = title.isEmpty ? .imageOnly : .imageLeft
        let label = count == 0 ? "MochiMount · \(state)" : "MochiMount · \(count) 个上传进行中 · \(title)"
        button.toolTip = label
        button.setAccessibilityLabel(label)

        volumeSummary.title = state
        files.isEnabled = cloud.isConfigured
        transfers.title = count == 0 ? "传输队列" : "传输队列（\(count) 项进行中）"
        for (index, row) in activeRows.enumerated() {
            row.isHidden = index >= count
            guard index < count else { continue }
            let job = running[index]
            let name = job.name.components(separatedBy: .controlCharacters).joined(separator: " ")
            let compact = name.count > 38 ? String(name.prefix(25)) + "…" + String(name.suffix(10)) : name
            let sent = WorkspaceFormat.bytes(job.bytesDone)
            let total = job.totalBytes.map { " / " + WorkspaceFormat.bytes($0) } ?? ""
            row.title = "\(compact) · 已发送 \(sent)\(total)"
            row.toolTip = name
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

    @objc private func openOverview() { show("overview") }
    @objc private func openFiles() { show("files") }
    @objc private func openTransfers() { show("transfers") }
    @objc private func openSettings() { show("connection") }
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
