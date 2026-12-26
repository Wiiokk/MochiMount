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

// Uploads from the menu start exclusively via an explicit file chooser.
// Finder owns all drag-and-drop sessions, including file moves.
@MainActor
final class MenuUploadController: NSObject {
    private enum Choice {
        case folder([String])
        case browse

        var title: String {
            switch self {
            case .folder(let path): return path.isEmpty ? tr("123云盘") : path.joined(separator: " › ")
            case .browse: return tr("选择其他文件夹…")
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
    private let menu = NSMenu(title: tr("选择文件上传"))
    let menuItem = NSMenuItem(title: tr("选择文件上传"), action: nil, keyEquivalent: "")

    init(cloud: CloudModel, workspace: WorkspaceModel) {
        self.cloud = cloud
        self.workspace = workspace
        super.init()
        menu.autoenablesItems = false
        menuItem.image = NSImage(systemSymbolName: "tray.and.arrow.down", accessibilityDescription: nil)
        menuItem.submenu = menu
    }

    private var domain: Domain? {
        guard cloud.nativeFinderEnabled, !cloud.savedReadOnly, let account = cloud.savedConnectionID,
              let path = cloud.mountedPath else { return nil }
        return Domain(account: account, root: URL(fileURLWithPath: path, isDirectory: true))
    }

    func refreshMenu() {
        menu.removeAllItems()
        add(tr("整包核对…"), to: menu, symbol: "checklist") { [weak self] in
            guard let self else { return }
            DeliveryDesk.show(workspace: self.workspace)
        }
        menu.addItem(.separator())
        if !NetworkPolicy.shared.privateMenu, let key = cloud.savedConnectionID, let path = cloud.mountedPath, cloud.nativeFinderEnabled {
            let favorites = store.favorites(for: key)
            if !favorites.isEmpty {
                let shortcuts = NSMenu(title: tr("在访达中打开"))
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
            let hint = cloud.savedReadOnly ? tr("当前连接为只读") : tr("请先启用访达位置")
            menu.addItem(withTitle: hint, action: nil, keyEquivalent: "").isEnabled = false
            return
        }
        let favorites = NetworkPolicy.shared.privateMenu ? [] : store.favorites(for: domain.account)
        menu.addItem(.sectionHeader(title: tr("上传到")))
        for choice in [Choice.folder([])] + favorites.map(Choice.folder) + [.browse] {
            add(choice.title, to: menu, symbol: choice.symbol) { [weak self] in
                guard let self else { return }
                self.chooseSources(for: choice, domain: domain)
            }
        }
        menu.addItem(.separator())
        add(tr("添加常用目录…"), to: menu, symbol: "folder.badge.plus") { [weak self] in
            guard let self else { return }
            self.withActiveDomain(domain) { active in
                guard let folder = self.chooseFolder(in: active.root, title: tr("添加常用目录")) else { return }
                try self.store.add(folder, in: active.root, account: active.account)
            }
        }
        if !favorites.isEmpty {
            let remove = NSMenu(title: tr("移除常用目录"))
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
        panel.title = tr("选择要投递的文件或文件夹")
        panel.prompt = tr("下一步")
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
        panel.prompt = requiresRoot ? tr("允许投递") : tr("选择目录")
        panel.message = requiresRoot ? tr("选择当前「123云盘」根目录，允许 MochiMount 向其中投递文件。这项授权会为此账号保存。") : tr("请选择「123云盘」内的文件夹。")
        panel.directoryURL = root
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        let restriction = DropFolderPanelDelegate(root: root, requiresRoot: requiresRoot)
        panel.delegate = restriction
        return withExtendedLifetime(restriction) { panel.runModal() == .OK ? panel.url : nil }
    }

    private func deliver(_ sources: DropSources, choice: Choice, expected: Domain) {
        withActiveDomain(expected) { active in
            var scope = self.store.openGrant(in: active.root, account: active.account)
            if scope == nil {
                guard let root = self.chooseFolder(in: active.root, title: tr("授权投递到 123云盘"), requiresRoot: true) else { return }
                let started = root.startAccessingSecurityScopedResource()
                defer { if started { root.stopAccessingSecurityScopedResource() } }
                try self.store.saveGrant(root, account: active.account)
                scope = self.store.openGrant(in: active.root, account: active.account)
            }
            guard let root = scope else { throw CloudFailure(tr("未取得「123云盘」的目录授权，请重新选择根目录。")) }
            defer { root.stopAccessingSecurityScopedResource() }
            let destination: URL
            switch choice {
            case .folder(let path): destination = try DropDestinations.folder(path, in: root)
            case .browse:
                guard let chosen = self.chooseFolder(in: root, title: tr("选择投递目录")) else { return }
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
                    throw CloudFailure(tr("访达位置已变更，请重新选择投递目录。"))
                }
                try perform(Domain(account: current.account, root: root))
            } catch {
                NSApp.activate()
                let alert = NSAlert()
                alert.messageText = tr("无法使用投递目录")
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
                throw CloudFailure(tr("请选中「123云盘」根目录，以便常用目录在下次启动时仍可投递。"))
            }
            return
        }
        _ = try DropDestinations.components(of: url, in: root)
    }
}
