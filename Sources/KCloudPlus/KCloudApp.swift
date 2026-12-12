import AppKit
import SwiftUI

@main
struct KCloudApp: App {
    // A distinct restoration ID keeps pre-background-launch workspace snapshots
    // from opening the old window before AppKit delivers the initial Apple event.
    static let workspaceWindowID = "workspace"
    @NSApplicationDelegateAdaptor(KCloudRuntime.self) private var runtime
    @Environment(\.openWindow) private var openWindow

    init() {
        let defaults = UserDefaults.standard
        let frameKey = "NSWindow Frame " + Self.workspaceWindowID
        if defaults.object(forKey: frameKey) == nil,
           let previousFrame = defaults.string(forKey: "NSWindow Frame main") {
            defaults.set(previousFrame, forKey: frameKey)
        }
    }

    var body: some Scene {
        Window("MochiMount", id: Self.workspaceWindowID) {
            CloudWindowRoot(runtime: runtime)
        }
        .defaultSize(width: 1040, height: 738)
        .launchFromRuntime()
        .onChange(of: Self.workspaceWindowID, initial: true) { _, id in
            // The scene exists at login even when its content has never appeared.
            let open = openWindow
            runtime.setWindowOpener { open(id: id) }
        }
        .commands { CloudCommands(model: runtime.cloud, show: runtime.show) }
    }
}

private extension Scene {
    func launchFromRuntime() -> some Scene {
        if #available(macOS 15.0, *) {
            return defaultLaunchBehavior(.suppressed).restorationBehavior(.disabled)
        }
        return self
    }
}

@MainActor
struct CloudWindowRoot: View {
    let runtime: KCloudRuntime

    var body: some View {
        CloudRootView(model: runtime.cloud, workspace: runtime.workspace)
            .mochiWindowBacking()
            .background {
                if #unavailable(macOS 15.0) { SonomaWindowRestoration() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                runtime.cloud.refreshState()
                runtime.cloud.refreshLoginItem()
            }
    }
}

private struct SonomaWindowRestoration: NSViewRepresentable {
    final class Attachment: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.isRestorable = false
        }
    }

    func makeNSView(context: Context) -> Attachment { Attachment() }
    func updateNSView(_ view: Attachment, context: Context) {}
}

@MainActor
private struct CloudCommands: Commands {
    @ObservedObject var model: CloudModel
    let show: (String) -> Void
    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("关于 MochiMount") { BuildInfoPanel.show(model: model) }
        }
        CommandGroup(replacing: .appSettings) {
            Button("偏好设置…") { show("advanced") }
                .keyboardShortcut(",", modifiers: .command)
        }
        CommandMenu("云盘") {
            Button("搜索云盘…") { SearchWindow.show(model) }
                .keyboardShortcut("f", modifiers: [.shift, .command])
            Divider()
            Button("启用访达位置") { model.mount() }.disabled(model.isBusy || model.isMounted || !model.isConfigured)
            Button("在访达中打开") { model.openVolume() }.disabled(!model.isMounted)
            Button("停用访达位置") { model.unmount() }.disabled(!model.isMounted || model.isBusy)
            Divider()
            Button("测试连接") { model.testConnection() }.disabled(model.isBusy || !model.isConfigured)
        }
    }
}
