import AppKit
import SwiftUI

@MainActor private final class FolderInteraction: ObservableObject {
    @Published var hovering = false
}

/// The home window is a volume cover and a compact inspector. Files themselves live in Finder.
@MainActor struct MochiVolumeHome: View {
    @ObservedObject var model: CloudModel
    @ObservedObject var workspace: WorkspaceModel
    let openConnection: () -> Void
    let openTransfers: () -> Void
    let openSettings: () -> Void
    let requestDisable: () -> Void
    @StateObject private var interaction = FolderInteraction()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let folder = Bundle.main.url(forResource: "VolumeFolder", withExtension: "png").flatMap(NSImage.init(contentsOf:))
    private var waitingForFinder: Bool { model.nativeFinderRegistered && !model.nativeFinderEnabled }
    private var primaryTitle: String {
        if !model.isConfigured { return "连接 123云盘" }
        if waitingForFinder { return "前往访达启用" }
        return model.nativeFinderEnabled ? "在访达中打开" : "启用访达位置"
    }
    private var stateTitle: String {
        if model.nativeFinderEnabled { return model.connectionHealth == .offline ? "离线" : "访达位置已启用" }
        if waitingForFinder { return "等待访达授权" }
        return model.isConfigured ? "已保存连接" : "尚未连接"
    }
    private var hint: String {
        if !model.isConfigured { return "添加你的 WebDAV 授权，在访达中使用云盘。" }
        if waitingForFinder { return "打开访达，在「123云盘」横幅中点按「启用」。" }
        if model.nativeFinderEnabled { return "在访达中浏览、上传和固定离线文件。" }
        return "启用后，可从访达侧边栏访问这个云盘。"
    }
    private var disabled: Bool { model.nativeFinderBusy || model.isBusy }

    private func primaryAction() {
        if !model.isConfigured { openConnection() }
        else if waitingForFinder || model.nativeFinderEnabled { model.openNativeFinder() }
        else { model.mount() }
    }

    var body: some View {
        GeometryReader { geometry in
            let narrow = geometry.size.width < 660
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .center, spacing: narrow ? 4 : 16) {
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: 7) {
                                Circle().fill(model.nativeFinderEnabled ? Color.green : Workbench.stone).frame(width: 6, height: 6)
                                Text(stateTitle).foregroundStyle(.secondary).font(.callout)
                            }
                            Text("123云盘")
                                .font(.custom("Songti SC", fixedSize: narrow ? 48 : 58).weight(.bold))
                                .foregroundStyle(Workbench.ink).padding(.top, 7)
                                .accessibilityAddTraits(.isHeader)
                            Text(hint).font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true).padding(.top, 6)
                            HStack(spacing: 8) {
                                Button(action: primaryAction) {
                                    Label(primaryTitle, systemImage: model.isConfigured ? "arrow.up.forward.square" : "link")
                                }.buttonStyle(.borderedProminent).tint(Workbench.buttonFill).controlSize(.large).disabled(disabled)
                                if model.isConfigured {
                                    Menu {
                                        Button("管理连接…", action: openConnection)
                                        Button("重新检查位置") { model.refreshNativeFinder() }.disabled(disabled)
                                        if model.nativeFinderRegistered {
                                            Divider()
                                            Button("停用访达位置…", role: .destructive, action: requestDisable).disabled(disabled)
                                        }
                                    } label: { Image(systemName: "ellipsis").frame(width: 17) }
                                    .menuIndicator(.hidden).fixedSize().help("访达位置操作").accessibilityLabel("访达位置操作")
                                }
                            }.padding(.top, 22)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Button(action: primaryAction) {
                            Group {
                                if let image = Self.folder {
                                    Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
                                } else {
                                    Image(systemName: "folder.fill").resizable().scaledToFit().foregroundStyle(Workbench.sand).padding(30)
                                }
                            }.offset(y: interaction.hovering && !reduceMotion ? -3 : 0)
                                .frame(width: narrow ? 182 : min(geometry.size.width * 0.36, 315))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(disabled)
                            .onHover { inside in
                                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { interaction.hovering = inside }
                            }.accessibilityLabel(primaryTitle).help(primaryTitle)
                    }
                    .padding(.top, narrow ? 27 : 41)
                    .padding(.bottom, narrow ? 28 : 36)

                    Rectangle().fill(Workbench.ink.opacity(0.48)).frame(height: 1)
                    HStack(alignment: .top, spacing: narrow ? 22 : 34) {
                        VStack(alignment: .leading, spacing: 0) {
                            sectionHeading("位置资料")
                            info("访问权限", model.isConfigured ? (model.savedReadOnly ? "只读" : "按云端授权读写") : "待连接")
                            info("闲置下载", model.savedFinderCacheHours == 24 ? "保留 24 小时" : "保留 \(model.savedFinderCacheHours / 24) 天")
                            info("最近检查", model.lastCheck?.formatted(date: .abbreviated, time: .shortened) ?? "尚未检查")
                            Button("调整偏好…", action: openSettings).buttonStyle(.link).padding(.top, 13)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Rectangle().fill(Workbench.border).frame(width: 1).accessibilityHidden(true)
                        transferDetails.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.top, 22).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 24)
                }
                .frame(maxWidth: 900, alignment: .leading)
                .padding(.horizontal, narrow ? 24 : 40)
                .frame(maxWidth: .infinity)
            }
        }
        .background(Workbench.background)
    }

    private func sectionHeading(_ title: String) -> some View {
        Text(title).font(.system(size: 17, weight: .semibold)).foregroundStyle(Workbench.ink)
            .padding(.bottom, 13).accessibilityAddTraits(.isHeader)
    }

    private func info(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: 1)
            Text(value).multilineTextAlignment(.trailing).foregroundStyle(Workbench.ink)
        }.font(.callout).padding(.vertical, 5)
    }

    @ViewBuilder private var transferDetails: some View {
        let active = workspace.jobs.first { $0.state == .running || $0.state == .queued }
        VStack(alignment: .leading, spacing: 0) {
            sectionHeading("文件传输")
            if let active {
                Label(active.name, systemImage: "arrow.up.circle").lineLimit(1).truncationMode(.middle)
                if let total = active.totalBytes, total > 0 {
                    ProgressView(value: min(1, max(0, Double(active.bytesDone) / Double(total)))).padding(.top, 8)
                }
            } else if let recent = workspace.jobs.first, recent.state == .failed {
                Label("有上传需要处理", systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
            } else {
                Label("当前没有上传任务", systemImage: "tray").font(.callout).foregroundStyle(.secondary)
            }
            Button("查看传输队列", action: openTransfers).buttonStyle(.link).padding(.top, 15)
        }
    }
}
