import AppKit
import SwiftUI

@main
struct KCloudApp: App {
    @NSApplicationDelegateAdaptor(KCloudRuntime.self) private var runtime

    var body: some Scene {
        Window("MochiMount", id: "main") {
            CloudWindowRoot(runtime: runtime)
        }
        .defaultSize(width: 990, height: 700)
        .commands { CloudCommands(model: runtime.cloud, show: runtime.show) }
    }
}

@MainActor
struct CloudWindowRoot: View {
    let runtime: KCloudRuntime
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        CloudRootView(model: runtime.cloud, workspace: runtime.workspace)
            .mochiWindowBacking()
            .onAppear {
                let action = openWindow
                runtime.setWindowOpener { action(id: "main") }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                runtime.cloud.refreshState()
                runtime.cloud.refreshLoginItem()
            }
    }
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
            Button("连接设置…") { show("connection") }
                .keyboardShortcut(",", modifiers: .command)
        }
        CommandMenu("云盘") {
            Button("启用访达位置") { model.mount() }.disabled(model.isBusy || model.isMounted || !model.isConfigured)
            Button("在访达中打开") { model.openVolume() }.disabled(!model.isMounted)
            Button("停用访达位置") { model.unmount() }.disabled(!model.isMounted || model.isBusy)
            Divider()
            Button("测试连接") { model.testConnection() }.disabled(model.isBusy || !model.isConfigured)
        }
    }
}
