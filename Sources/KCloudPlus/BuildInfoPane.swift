import AppKit
import SwiftUI

@MainActor
enum BuildInfoPanel {
    private static var controller: NSWindowController?

    static func show(model: CloudModel) {
        if controller == nil {
            let view = NSHostingController(rootView: BuildInfoPane(model: model))
            let window = NSWindow(contentViewController: view)
            window.title = tr("关于 MochiMount")
            window.backgroundColor = NSColor(Workbench.background)
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            controller = NSWindowController(window: window)
        }
        controller?.showWindow(nil)
        NSApp.activate()
    }
}

@MainActor private final class BuildProbeState: ObservableObject {
    @Published var extensionBuild: MochiBuild?
    @Published var note = ""
    @Published var checking = false
    @Published var revision = 0
}

@MainActor
private struct BuildInfoPane: View {
    @ObservedObject var model: CloudModel
    @StateObject private var state = BuildProbeState()

    private let host = MochiBuild(info: Bundle.main.infoDictionary, url: Bundle.main.bundleURL)
    private var expectedExtension: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LoginItems/123云盘.app/Contents/PlugIns/KCloudProvider.appex")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                CloudBrandMark(side: 60)
                VStack(alignment: .leading, spacing: 3) {
                    Text("MochiMount").font(.title.weight(.semibold)).foregroundStyle(Workbench.ink)
                        .accessibilityAddTraits(.isHeader)
                    Text(host?.label ?? tr("开发构建")).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Label(tr("当前启动位置"), systemImage: "macwindow").font(.headline)
                    Text(Bundle.main.bundleURL.path).font(.callout).textSelection(.enabled)
                        .foregroundStyle(.secondary).lineLimit(3).truncationMode(.middle)
                        .help(Bundle.main.bundleURL.path)
                }
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Label(state.extensionBuild?.reportedBySystem == true ? tr("macOS 指定的访达扩展") : tr("响应中的访达扩展"), systemImage: "externaldrive.badge.icloud").font(.headline)
                    if state.checking {
                        HStack { ProgressView().controlSize(.small); Text(tr("正在查询访达…")) }
                    } else if let stamp = state.extensionBuild, let host {
                        let matches = host.sameRelease(as: stamp)
                        let sameCopy = stamp.bundleURL.resolvingSymlinksInPath().path == expectedExtension.resolvingSymlinksInPath().path
                        Label(stamp.label, systemImage: matches && sameCopy ? "checkmark.circle" : "exclamationmark.triangle")
                            .foregroundStyle(matches && sameCopy ? Workbench.verified : Workbench.ink)
                        if !matches || !sameCopy {
                            Text(matches ? tr("访达正在使用另一份 MochiMount。") : tr("访达扩展与主程序的版本不一致。"))
                                .fontWeight(.medium)
                            Text(stamp.bundleURL.path).textSelection(.enabled)
                            Text(tr("请等当前传输结束，退出各副本，从要使用的「应用程序」副本重新打开，然后再次检查。"))
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text(state.note).foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .mochiPaper()
            HStack(spacing: 10) {
                Button(tr("在访达显示主程序")) { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
                    .mochiSecondaryControl()
                Spacer()
                Button(tr("重新检查")) { state.revision += 1 }.buttonStyle(MochiButtonStyle()).disabled(state.checking)
            }
        }
        .padding(20)
        .frame(width: 455, alignment: .leading)
        .background(Workbench.background)
        .fixedSize(horizontal: false, vertical: true)
        .task(id: Probe(revision: state.revision, account: model.savedConnectionID, enabled: model.nativeFinderEnabled)) {
            state.checking = true
            state.extensionBuild = nil
            let account = model.savedConnectionID
            do {
                let result: MochiBuild?
                if let account { result = try await NativeProviderHost.runtimeBuild(account: account) }
                else { result = nil }
                guard !Task.isCancelled else { return }
                state.extensionBuild = result
                state.note = account == nil ? tr("设置连接并启用「123云盘」后，可以检查扩展版本。") : tr("访达位置尚未启用或已断开。")
            } catch {
                guard !Task.isCancelled else { return }
                state.note = error.localizedDescription
            }
            state.checking = false
        }
    }

    private struct Probe: Equatable {
        let revision: Int
        let account: String?
        let enabled: Bool
    }
}
