import AppKit
import SwiftUI

@MainActor struct MochiVolumeHome: View {
    @ObservedObject var model: CloudModel
    @ObservedObject var workspace: WorkspaceModel
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    let openConnection: () -> Void
    let openTransfers: () -> Void
    let openTransfer: (UUID) -> Void
    let openStorage: () -> Void
    let openIssues: () -> Void
    let openSettings: () -> Void
    let requestDisable: () -> Void

    private static let folder = Bundle.main.url(forResource: "VolumeFolder", withExtension: "png").flatMap(NSImage.init(contentsOf:))
    private var waitingForFinder: Bool { model.nativeFinderRegistered && !model.nativeFinderEnabled }
    private var primaryTitle: String {
        if !model.isConfigured { return "连接 123云盘" }
        if waitingForFinder { return "前往访达启用" }
        return model.nativeFinderEnabled ? "在访达中打开" : "启用访达位置"
    }
    private var stateTitle: String {
        if model.nativeFinderEnabled {
            switch model.connectionHealth {
            case .offline: return "离线 · 可用文件仍可打开"
            case .recovering: return "正在恢复连接"
            case .needsAttention: return "连接需要处理"
            case .checking: return "正在检查连接"
            default: return "访达位置已启用"
            }
        }
        if waitingForFinder { return "等待访达授权" }
        return model.isConfigured ? "已保存连接" : "尚未连接"
    }
    private var stateColor: Color {
        if model.connectionHealth == .needsAttention { return .orange }
        if model.nativeFinderEnabled && model.connectionHealth == .healthy { return Workbench.verified }
        return Workbench.stone
    }
    private var hint: String {
        if !model.isConfigured { return "在访达里使用你的 WebDAV 授权目录。" }
        if waitingForFinder { return "在访达的「123云盘」横幅中点按「启用」。" }
        if model.nativeFinderEnabled {
            return model.savedReadOnly ? "当前以只读方式打开云盘。" : "在访达中浏览、上传和保留离线文件。"
        }
        return "从访达侧边栏打开云盘。"
    }

    private var disabled: Bool { model.nativeFinderBusy || model.isBusy }
    private var lastConfirmation: RecentUpload? { workspace.recentUploads.first { $0.confirmation != nil } }

    private func primaryAction() {
        if !model.isConfigured { openConnection() }
        else if waitingForFinder || model.nativeFinderEnabled { model.openNativeFinder() }
        else { model.mount() }
    }

    var body: some View {
        GeometryReader { geometry in
            let narrow = geometry.size.width < 655
            ScrollView {
                VStack(alignment: .leading, spacing: 23) {
                    archiveCover(narrow: narrow)
                    if narrow {
                        VStack(alignment: .leading, spacing: 17) {
                            recentActivity
                            volumeStatus
                        }
                    } else {
                        HStack(alignment: .top, spacing: 20) {
                            recentActivity.frame(maxWidth: .infinity, alignment: .leading)
                            volumeStatus.frame(maxWidth: 295, alignment: .leading)
                        }
                    }
                }
                .frame(maxWidth: 1010, alignment: .leading)
                .padding(.horizontal, narrow ? 24 : 35).padding(.top, narrow ? 23 : 28).padding(.bottom, 32)
                .frame(maxWidth: .infinity)
            }.mochiScrollEdge()
        }
        .task(id: model.savedConnectionID) {
            if model.isConfigured {
                if workspace.combinedCacheUsage == nil { workspace.refreshCacheUsage() }
                workspace.refreshFinderActivity()
            }
        }
        .onChange(of: model.nativeFinderEnabled) { _, _ in
            workspace.refreshCacheUsage()
            workspace.refreshFinderActivity()
        }
    }

    private func archiveCover(narrow: Bool) -> some View {
        let margin: CGFloat = narrow ? 18 : 25
        let outline = RoundedRectangle(cornerRadius: 13, style: .continuous)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Circle().fill(stateColor).frame(width: 7, height: 7)
                    .overlay(Circle().strokeBorder(.primary.opacity(0.18), lineWidth: 0.7))
                    .accessibilityHidden(true)
                Text(stateTitle).font(.caption.weight(.semibold))
                    .foregroundStyle(Workbench.ink).contentTransition(.opacity).mochiFeedback(stateTitle)
            }
            .padding(.leading, 14).padding(.trailing, 25).frame(height: 27)
            .background {
                FolderIndexTab().fill(Workbench.sand)
                    .overlay { FolderIndexTab().stroke(Workbench.border, lineWidth: 0.9) }
                    .accessibilityHidden(true)
            }
            .padding(.leading, 13)

            VStack(spacing: 0) {
                cover(narrow: narrow)
                    .padding(.horizontal, margin).padding(.vertical, narrow ? 16 : 19)
                    .background(alignment: .trailing) { illustrationGrid }
                Rectangle().fill(Workbench.border).frame(height: 1)
                overview(narrow: narrow)
                    .padding(.horizontal, narrow ? 8 : 10).padding(.vertical, 7)
                    .background(Workbench.inset)
            }
            .background(LinearGradient(colors: [Workbench.inset, Workbench.sand.opacity(0.58)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing))
            .clipShape(outline)
            .overlay { outline.strokeBorder(Workbench.border, lineWidth: contrast == .increased ? 1.4 : 1) }
            .background {
                outline.fill(Workbench.sand)
                    .overlay { outline.strokeBorder(Workbench.border) }
                    .padding(.horizontal, 3).offset(y: 3)
                    .shadow(color: .black.opacity(scheme == .dark ? 0.26 : 0.09), radius: 5, y: 3)
                    .accessibilityHidden(true)
            }
        }
        .padding(.bottom, 3)
    }

    private var illustrationGrid: some View {
        Canvas { context, size in
            var dots = Path()
            for x in stride(from: 4.0, to: size.width, by: 9) {
                for y in stride(from: 4.0, to: size.height, by: 9) {
                    dots.addEllipse(in: CGRect(x: x, y: y, width: 1.25, height: 1.25))
                }
            }
            context.fill(dots, with: .color(Workbench.accent.opacity(scheme == .dark ? 0.28 : 0.19)))
        }
        .frame(maxWidth: 290)
        .mask(LinearGradient(colors: [.clear, .black, .black], startPoint: .leading, endPoint: .trailing))
        .allowsHitTesting(false).accessibilityHidden(true)
    }

    private func cover(narrow: Bool) -> some View {
        HStack(alignment: .center, spacing: narrow ? 8 : 18) {
            VStack(alignment: .leading, spacing: 0) {
                Text("123云盘")
                    .font(.custom("Songti SC", fixedSize: narrow ? 43 : 52).weight(.bold))
                    .foregroundStyle(Workbench.ink).accessibilityAddTraits(.isHeader)
                Text(hint).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 3)
                HStack(spacing: 8) {
                    Button(action: primaryAction) {
                        Label(primaryTitle, systemImage: model.isConfigured ? "arrow.up.forward.square" : "link")
                    }
                    .buttonStyle(MochiButtonStyle()).controlSize(.large).disabled(disabled)
                    if model.isConfigured {
                        Menu {
                            Button("管理连接…", systemImage: "network", action: openConnection)
                            Button("重新检查位置", systemImage: "arrow.clockwise") { model.refreshNativeFinder() }.disabled(disabled)
                            if model.nativeFinderRegistered {
                                Divider()
                                Button("停用访达位置…", role: .destructive, action: requestDisable).disabled(disabled)
                            }
                        } label: {
                            Image(systemName: "ellipsis").frame(width: 29, height: 28).mochiGlassSurface(interactive: true)
                        }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .help("访达位置操作").accessibilityLabel("访达位置操作")
                    }
                }.padding(.top, 15)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Group {
                if let image = Self.folder {
                    Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
                } else {
                    Image(systemName: "folder.fill").resizable().scaledToFit().foregroundStyle(Workbench.sand).padding(25)
                }
            }
            .frame(width: narrow ? 145 : 198)
            .accessibilityHidden(true)
        }
    }

    private func overview(narrow: Bool) -> some View {
        let last = lastConfirmation
        let controls = [GridItem(.flexible(minimum: 100), spacing: 1), GridItem(.flexible(minimum: 100), spacing: 1)]
        let columns = narrow ? controls : controls + controls
        return LazyVGrid(columns: columns, spacing: 3) {
            metric("云端已确认", divided: false, value: last.map { $0.date.formatted(date: .omitted, time: .shortened) } ?? "—",
                   symbol: "checkmark.icloud", tint: Workbench.verified, hint: last?.name ?? "查看上传记录", action: {
                       if let last, workspace.jobs.contains(where: { $0.id == last.id }) { openTransfer(last.id) }
                       else { openTransfers() }
                   })
            metric("文件传输", divided: true, value: workspace.activeTransferCount == 0 ? "空闲" : "\(workspace.activeTransferCount) 项",
                   symbol: "arrow.up.arrow.down", tint: Workbench.accent,
                   hint: workspace.activeTransferCount == 0 ? "查看传输队列" : "上传 \(workspace.activeUploadCount) · 下载 \(workspace.activeDownloadCount)",
                   action: openTransfers)
            metric("本机缓存", divided: !narrow, value: workspace.combinedCacheUsage.map { WorkspaceFormat.bytes($0.totalBytes) } ?? "—",
                   symbol: "internaldrive", tint: Workbench.storageFreeable,
                   hint: workspace.combinedCacheUsage.map { WorkspaceFormat.bytes($0.reclaimableBytes) + " 可尝试释放" } ?? "查看本机存储",
                   action: openStorage)
            metric("同步问题", divided: true, value: workspace.syncIssues.isEmpty ? "无待处理" : "\(workspace.syncIssues.count) 项",
                   symbol: "exclamationmark.bubble", tint: workspace.syncIssues.isEmpty ? Workbench.stone : .orange,
                   hint: "查看问题与处理记录", action: openIssues)
        }
    }

    private func metric(_ name: String, divided: Bool, value: String, symbol: String, tint: Color, hint: String,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: symbol).foregroundStyle(tint)
                    Text(name).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    Spacer(minLength: 1)
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary).accessibilityHidden(true)
                }
                Text(value).font(.system(size: 22, weight: .medium, design: .rounded)).monospacedDigit()
                    .foregroundStyle(Workbench.ink).lineLimit(1).minimumScaleFactor(0.70)
                Text(hint).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            .padding(.horizontal, 12).padding(.vertical, 7).frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) {
                if divided {
                    Rectangle().fill(Workbench.border).frame(width: 1).padding(.vertical, 9)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityElement(children: .combine)
    }

    private var recentActivity: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("最近活动").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(action: openTransfers) { Label("查看全部", systemImage: "arrow.right") }
                    .buttonStyle(MochiButtonStyle()).controlSize(.small)
            }
            let jobs = Array(workspace.jobs.prefix(4))
            if jobs.isEmpty {
                Label("暂无传输记录", systemImage: "tray").font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 24)
            } else {
                VStack(spacing: 0) {
                    ForEach(jobs) { job in
                        activityRow(job)
                        if job.id != jobs.last?.id { Divider().padding(.leading, 32) }
                    }
                }.padding(.horizontal, 11).background(Workbench.inset, in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    private func activityRow(_ job: CloudTransferItem) -> some View {
        Button { openTransfer(job.id) } label: {
            HStack(spacing: 8) {
                FileGlyph(name: job.name, directory: false, side: 23)
                VStack(alignment: .leading, spacing: 3) {
                    Text(job.name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    let direction = job.isUpload ? "上传" : "下载"
                    Text(direction + " · " + job.date.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 5)
                if job.state == .running, let total = job.totalBytes, total > 0 {
                    let percent = Int((min(1, Double(job.bytesDone) / Double(total)) * 100).rounded(.down))
                    Text(job.isUpload && percent == 100 ? "等待云端确认" : "\(percent)%").monospacedDigit()
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(activityStatus(job)).font(.caption).foregroundStyle(job.uploadConfirmation == nil ? Color.secondary : Workbench.verified)
                }
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            .padding(.vertical, 8).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func activityStatus(_ job: CloudTransferItem) -> String {
        switch job.state {
        case .queued: return "等待中"
        case .running: return "传输中"
        case .paused: return "已暂停"
        case .succeeded: return job.uploadConfirmation == nil ? "已完成" : "云端已确认"
        case .failed: return "需处理"
        case .cancelled: return "已取消"
        }
    }

    private var volumeStatus: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("连接与存储").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(action: openSettings) { Image(systemName: "slider.horizontal.3") }
                    .buttonStyle(MochiButtonStyle()).controlSize(.small).accessibilityLabel("调整缓存与连接设置").help("偏好设置")
            }
            VStack(alignment: .leading, spacing: 8) {
                detail("连接状态", model.connectionHealth.title)
                detail("最近检查", model.lastCheck?.formatted(date: .abbreviated, time: .shortened) ?? "尚未检查")
                detail("闲置下载", model.savedFinderCacheHours == 24 ? "保留 24 小时" : "保留 \(model.savedFinderCacheHours / 24) 天")
                if let usage = workspace.combinedCacheUsage {
                    CacheStorageBar(usage: usage, height: 7).padding(.top, 3)
                }
            }
            .padding(11).background(Workbench.inset, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private func detail(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(label).foregroundStyle(.secondary).layoutPriority(1)
            Spacer(minLength: 3)
            Text(value).monospacedDigit().foregroundStyle(Workbench.ink).lineLimit(1)
        }
        .font(.caption)
    }
}

/// Outlines the small index tab behind the paper cover. Its width follows the live status text.
private struct FolderIndexTab: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        var path = Path()
        path.move(to: CGPoint(x: 0, y: h))
        path.addLine(to: CGPoint(x: 0, y: 8))
        path.addQuadCurve(to: CGPoint(x: 8, y: 0), control: .zero)
        path.addLine(to: CGPoint(x: w - 22, y: 0))
        path.addQuadCurve(to: CGPoint(x: w - 14, y: 6), control: CGPoint(x: w - 17, y: 0))
        path.addLine(to: CGPoint(x: w - 5, y: h - 4))
        path.addQuadCurve(to: CGPoint(x: w, y: h), control: CGPoint(x: w - 3, y: h))
        path.closeSubpath()
        return path
    }
}
