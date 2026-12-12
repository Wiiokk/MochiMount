import AppKit
import SwiftUI
import UniformTypeIdentifiers

private final class DropSources {
    let urls: [URL]
    private let scopes: [URL]
    init(_ urls: [URL]) {
        self.urls = urls
        scopes = urls.filter { $0.startAccessingSecurityScopedResource() }
    }
    deinit { scopes.forEach { $0.stopAccessingSecurityScopedResource() } }
}

/// Registered drop view covering the button or a destination row. The real status button
/// continues to track ordinary left and right clicks and to expose its native menu via AX.
@MainActor
private final class DropSurface: NSView {
    var entered: (() -> Bool)?
    var received: (([URL]) -> Void)?
    weak var statusButton: NSStatusBarButton?
    var highlights = false
    private var accepting = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }
    override func mouseDown(with event: NSEvent) {
        if let statusButton { statusButton.mouseDown(with: event) } else { super.mouseDown(with: event) }
    }
    override func rightMouseDown(with event: NSEvent) {
        if let statusButton { statusButton.rightMouseDown(with: event) } else { super.rightMouseDown(with: event) }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        accepting = sender.draggingSourceOperationMask.contains(.copy)
            && sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            && entered?() == true
        needsDisplay = true
        return accepting ? .copy : []
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { accepting ? .copy : [] }
    override func draggingExited(_ sender: NSDraggingInfo?) { clear() }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { accepting }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard accepting, let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty else { clear(); return false }
        clear()
        received?(urls)
        return true
    }
    override func draggingEnded(_ sender: NSDraggingInfo) { clear() }
    private func clear() { accepting = false; needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard highlights else { return }
        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let edge = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 2), xRadius: 7, yRadius: 7)
        let face = accepting ? NSColor.selectedContentBackgroundColor.withAlphaComponent(0.22) : NSColor(Workbench.inset)
        face.setFill()
        edge.fill()
        let border = accepting ? NSColor.controlAccentColor : (highContrast ? .secondaryLabelColor : NSColor(Workbench.border))
        border.setStroke()
        edge.lineWidth = accepting || highContrast ? 1.5 : 0.75
        edge.stroke()
    }
}

@MainActor
final class DropTrayController: NSObject {
    private enum Choice {
        case folder([String])
        case browse

        var title: String {
            switch self {
            case .folder(let path): return path.isEmpty ? "123云盘" : path.joined(separator: " › ")
            case .browse: return "选择其他文件夹…"
            }
        }
        var symbol: String {
            switch self {
            case .folder(let path): return path.isEmpty ? "externaldrive" : "folder"
            case .browse: return "ellipsis.circle"
            }
        }
    }
    private struct Domain {
        let account: String
        let root: URL
    }
    private let cloud: CloudModel
    private let workspace: WorkspaceModel
    private let store = DropDestinations()
    private weak var button: NSStatusBarButton?
    private var tray: NSPanel?
    private var dragDomain: Domain?
    private var monitor: Timer?
    private var lastInside = Date()
    private var latestConfirmation = Date()
    private let menu = NSMenu(title: "麻薯投递口")
    let menuItem = NSMenuItem(title: "麻薯投递口", action: nil, keyEquivalent: "")

    init(cloud: CloudModel, workspace: WorkspaceModel) {
        self.cloud = cloud
        self.workspace = workspace
        super.init()
        menu.autoenablesItems = false
        menuItem.image = NSImage(systemSymbolName: "tray.and.arrow.down", accessibilityDescription: nil)
        menuItem.submenu = menu
    }

    func install(on button: NSStatusBarButton) {
        self.button = button
        let surface = DropSurface(frame: button.bounds)
        surface.statusButton = button
        surface.autoresizingMask = [.width, .height]
        surface.entered = { [weak self] in self?.showTray() == true }
        surface.received = { [weak self] urls in self?.accept(urls, choice: .folder([])) }
        button.addSubview(surface)
        button.setAccessibilityHelp("将文件拖到这里投递，或在菜单中选择麻薯投递口。")
    }

    private var domain: Domain? {
        guard cloud.nativeFinderEnabled, !cloud.savedReadOnly, let account = cloud.savedConnectionID,
              let path = cloud.mountedPath else { return nil }
        return Domain(account: account, root: URL(fileURLWithPath: path, isDirectory: true))
    }

    func refreshMenu() {
        menu.removeAllItems()
        add("整包核对…", to: menu, symbol: "checklist") { [weak self] in
            guard let self else { return }
            DeliveryDesk.show(workspace: self.workspace)
        }
        menu.addItem(.separator())
        if !NetworkPolicy.shared.privateMenu, let key = cloud.savedConnectionID, let path = cloud.mountedPath, cloud.nativeFinderEnabled {
            let favorites = store.favorites(for: key)
            if !favorites.isEmpty {
                let shortcuts = NSMenu(title: "在访达中打开")
                menu.addItem(withTitle: shortcuts.title, action: nil, keyEquivalent: "").submenu = shortcuts
                for folder in favorites {
                    add(Choice.folder(folder).title, to: shortcuts, symbol: "folder") { [weak self] in
                        guard let self, self.cloud.savedConnectionID == key, self.cloud.mountedPath == path else { return }
                        do {
                            let url = try DropDestinations.folder(folder, in: URL(fileURLWithPath: path, isDirectory: true))
                            NSWorkspace.shared.open(url)
                        } catch { NSAlert(error: error).runModal() }
                    }
                }
            }
        }
        guard let domain else {
            let hint = cloud.savedReadOnly ? "当前连接为只读" : "请先启用访达位置"
            menu.addItem(withTitle: hint, action: nil, keyEquivalent: "").isEnabled = false
            return
        }
        let favorites = NetworkPolicy.shared.privateMenu ? [] : store.favorites(for: domain.account)
        menu.addItem(.sectionHeader(title: "选择文件投递到"))
        for choice in [Choice.folder([])] + favorites.map(Choice.folder) + [.browse] {
            add(choice.title, to: menu, symbol: choice.symbol) { [weak self] in
                guard let self else { return }
                self.chooseSources(for: choice, domain: domain)
            }
        }
        menu.addItem(.separator())
        add("添加常用目录…", to: menu, symbol: "folder.badge.plus") { [weak self] in
            guard let self else { return }
            self.withActiveDomain(domain) { active in
                guard let folder = self.chooseFolder(in: active.root, title: "添加常用目录") else { return }
                try self.store.add(folder, in: active.root, account: active.account)
            }
        }
        if !favorites.isEmpty {
            let remove = NSMenu(title: "移除常用目录")
            let removeItem = menu.addItem(withTitle: remove.title, action: nil, keyEquivalent: "")
            removeItem.submenu = remove
            for path in favorites {
                add(Choice.folder(path).title, to: remove, symbol: "minus.circle") { [weak self] in
                    self?.store.remove(path, account: domain.account)
                }
            }
        }
    }

    private final class MenuAction: NSObject {
        let body: @MainActor () -> Void
        init(_ body: @escaping @MainActor () -> Void) { self.body = body }
        @MainActor @objc func run() { body() }
    }
    @discardableResult
    private func add(_ title: String, to menu: NSMenu, symbol: String, action: @escaping @MainActor () -> Void) -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: #selector(MenuAction.run), keyEquivalent: "")
        let target = MenuAction(action)
        item.target = target
        item.representedObject = target
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        return item
    }

    private func chooseSources(for choice: Choice, domain: Domain) {
        NSApp.activate()
        let panel = NSOpenPanel()
        panel.title = "选择要投递的文件或文件夹"
        panel.prompt = "下一步"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        deliver(DropSources(panel.urls), choice: choice, expected: domain)
    }

    private func chooseFolder(in root: URL, title: String, requiresRoot: Bool = false) -> URL? {
        NSApp.activate()
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = requiresRoot ? "允许投递" : "选择目录"
        panel.message = requiresRoot ? "选择当前「123云盘」根目录，允许 MochiMount 向其中投递文件。这项授权会为此账号保存。" : "请选择「123云盘」内的文件夹。"
        panel.directoryURL = root
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        let restriction = DropFolderPanelDelegate(root: root, requiresRoot: requiresRoot)
        panel.delegate = restriction
        return withExtendedLifetime(restriction) { panel.runModal() == .OK ? panel.url : nil }
    }

    private func showTray() -> Bool {
        guard let active = domain, let button, let window = button.window else { return false }
        if tray != nil { return true }
        let width: CGFloat = 254, rowHeight: CGFloat = 36
        let maxRows = max(0, Int(((window.screen?.visibleFrame.height ?? 450) - 150) / rowHeight) - 2)
        let favorites = NetworkPolicy.shared.privateMenu ? [] : store.favorites(for: active.account)
        let choices = [Choice.folder([])] + favorites.prefix(maxRows).map(Choice.folder) + [.browse]
        let height = 42 + rowHeight * CGFloat(choices.count) + 9
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.transient, .moveToActiveSpace, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        let backing = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        backing.material = .popover
        backing.state = .active
        backing.wantsLayer = true
        backing.layer?.cornerRadius = 13
        backing.layer?.masksToBounds = true
        panel.contentView = backing
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        backing.effectiveAppearance.performAsCurrentDrawingAppearance {
            backing.layer?.backgroundColor = NSColor(Workbench.binder).withAlphaComponent(reduceTransparency ? 1 : 0.9).cgColor
            backing.layer?.borderWidth = highContrast ? 1.5 : 1
            backing.layer?.borderColor = NSColor(highContrast ? Workbench.stone : Workbench.border).cgColor
        }
        let header = NSTextField(labelWithString: "投递到")
        header.font = .systemFont(ofSize: 12, weight: .semibold)
        header.frame = NSRect(x: 15, y: height - 30, width: width - 76, height: 17)
        backing.addSubview(header)
        let slot = NSBox(frame: NSRect(x: width - 50, y: height - 23, width: 32, height: 4))
        slot.boxType = .custom
        slot.cornerRadius = 2
        slot.fillColor = NSColor.secondaryLabelColor
        slot.borderWidth = 0
        slot.setAccessibilityElement(false)
        backing.addSubview(slot)
        for (index, choice) in choices.enumerated() {
            let row = DropSurface(frame: NSRect(x: 8, y: height - 40 - CGFloat(index + 1) * rowHeight, width: width - 16, height: rowHeight))
            row.highlights = true
            row.entered = { [weak self] in self?.domain?.account == active.account }
            row.received = { [weak self] urls in self?.accept(urls, choice: choice) }
            let icon = NSImageView(frame: NSRect(x: 10, y: 8, width: 21, height: 21))
            switch choice {
            case .folder(let path) where !path.isEmpty:
                icon.image = NSWorkspace.shared.icon(for: .folder)
            default:
                icon.image = NSImage(systemSymbolName: choice.symbol, accessibilityDescription: nil)
                icon.contentTintColor = .secondaryLabelColor
            }
            let label = NSTextField(labelWithString: choice.title)
            label.font = .systemFont(ofSize: 13, weight: .medium)
            label.lineBreakMode = .byTruncatingMiddle
            row.toolTip = choice.title
            label.frame = NSRect(x: 40, y: 9, width: row.frame.width - 51, height: 18)
            row.addSubview(icon)
            row.addSubview(label)
            backing.addSubview(row)
        }
        let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? anchor
        let x = min(max(anchor.midX - width / 2, screen.minX + 4), screen.maxX - width - 4)
        panel.setFrameTopLeftPoint(NSPoint(x: x, y: anchor.minY - 1))
        panel.orderFrontRegardless()
        tray = panel
        dragDomain = active
        pulse()
        lastInside = Date()
        let timer = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkHover() }
        }
        monitor = timer
        RunLoop.main.add(timer, forMode: .common)
        return true
    }

    private func pulse() {
        guard let button, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        button.wantsLayer = true
        let animation = CAKeyframeAnimation(keyPath: "transform.scale")
        animation.values = [1, 1.09, 1]
        animation.duration = 0.26
        button.layer?.add(animation, forKey: "mochiDrop")
    }

    func acknowledge(_ uploads: [RecentUpload]) {
        guard let latest = uploads.compactMap({ $0.confirmation?.confirmedAt }).max(),
              latest > latestConfirmation else { return }
        latestConfirmation = latest
        pulse()
    }

    private func checkHover() {
        guard let tray, let window = button?.window,
              domain?.account == dragDomain?.account else { dismiss(); return }
        let point = NSEvent.mouseLocation
        let inside = tray.frame.insetBy(dx: -5, dy: -5).contains(point) || window.frame.contains(point)
        // The physical button can be up before AppKit dispatches performDragOperation.
        if inside && NSEvent.pressedMouseButtons != 0 {
            lastInside = Date()
        } else if Date().timeIntervalSince(lastInside) > 0.32 { dismiss() }
    }

    func dismiss() {
        monitor?.invalidate()
        monitor = nil
        tray?.orderOut(nil)
        tray = nil
        dragDomain = nil
    }

    private func accept(_ sources: [URL], choice: Choice) {
        guard let expected = dragDomain else { return }
        let selection = DropSources(sources)
        dismiss()
        // Leave the AppKit drag session before showing a panel or asking File Provider for its URL.
        DispatchQueue.main.async { [weak self] in self?.deliver(selection, choice: choice, expected: expected) }
    }

    private func deliver(_ sources: DropSources, choice: Choice, expected: Domain) {
        withActiveDomain(expected) { active in
            var scope = self.store.openGrant(in: active.root, account: active.account)
            if scope == nil {
                guard let root = self.chooseFolder(in: active.root, title: "授权投递到 123云盘", requiresRoot: true) else { return }
                let started = root.startAccessingSecurityScopedResource()
                defer { if started { root.stopAccessingSecurityScopedResource() } }
                try self.store.saveGrant(root, account: active.account)
                scope = self.store.openGrant(in: active.root, account: active.account)
            }
            guard let root = scope else { throw CloudFailure("未取得「123云盘」的目录授权，请重新选择根目录。") }
            defer { root.stopAccessingSecurityScopedResource() }
            let destination: URL
            switch choice {
            case .folder(let path): destination = try DropDestinations.folder(path, in: root)
            case .browse:
                guard let chosen = self.chooseFolder(in: root, title: "选择投递目录") else { return }
                _ = try DropDestinations.components(of: chosen, in: root)
                destination = chosen
            }
            DropPreflightPresenter.present(sources: sources.urls, destination: destination, domainRoot: root,
                                            account: active.account, workspace: self.workspace)
        }
    }

    private func withActiveDomain(_ expected: Domain, perform: @escaping (Domain) throws -> Void) {
        Task {
            do {
                let state = try await NativeProviderHost.state(account: expected.account)
                guard let current = domain, current.account == expected.account, state.enabled,
                      let root = state.root, root.standardizedFileURL.path == expected.root.standardizedFileURL.path else {
                    throw CloudFailure("访达位置已变更，请重新选择投递目录。")
                }
                try perform(Domain(account: current.account, root: root))
            } catch {
                NSApp.activate()
                let alert = NSAlert()
                alert.messageText = "无法使用投递目录"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
    }
}

@MainActor private final class DropFolderPanelDelegate: NSObject, NSOpenSavePanelDelegate {
    let root: URL
    let requiresRoot: Bool
    init(root: URL, requiresRoot: Bool) { self.root = root; self.requiresRoot = requiresRoot }
    func panel(_ sender: Any, validate url: URL) throws {
        if requiresRoot {
            guard url.standardizedFileURL.path == root.standardizedFileURL.path else {
                throw CloudFailure("请选中「123云盘」根目录，以便常用目录在下次启动时仍可投递。")
            }
            return
        }
        _ = try DropDestinations.components(of: url, in: root)
    }
}
