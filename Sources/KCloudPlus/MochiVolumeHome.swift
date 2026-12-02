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
        return model.isConfigured ? "访达位置未启用" : "尚未连接"
    }
    private var stateColor: Color {
        if model.connectionHealth == .needsAttention { return .orange }
        if model.nativeFinderEnabled && model.connectionHealth == .healthy { return Workbench.verified }
        return Workbench.stone
    }
    private var hint: String {
        if !model.isConfigured { return "连接 WebDAV 账号后，可在访达侧边栏打开云盘。" }
        if waitingForFinder { return "在访达的「123云盘」横幅中点按「启用」。" }
        if model.nativeFinderEnabled {
            switch model.connectionHealth {
            case .offline: return "仍可打开本机已有的下载。"
            case .recovering: return "正在重新连接云盘，可先使用本机已有的下载。"
            case .needsAttention: return model.healthMessage.isEmpty ? "请在连接管理中检查云盘授权。" : model.healthMessage
            default: return (model.actualReadOnly ?? model.savedReadOnly)
                ? "访达中的「123云盘」当前为只读。" : "在访达侧边栏的「123云盘」中浏览和上传文件。"
            }
        }
        return "连接已保存。启用后，「123云盘」会出现在访达侧边栏。"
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
                VStack(alignment: .leading, spacing: 20) {
                    archiveCover(narrow: narrow)
                    overview(narrow: narrow)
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
                    .padding(.horizontal, margin).padding(.vertical, narrow ? 14 : 16)
                    .background(alignment: .trailing) { illustrationGrid }
                if model.isConfigured {
                    Divider().mochiTrayEdge()
                    uploadReceipt
                        .padding(.horizontal, margin).padding(.vertical, 12)
                        .background(Workbench.inset)
                }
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
                    .font(.custom("Songti SC", fixedSize: narrow ? 39 : 47).weight(.bold))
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
            .frame(width: narrow ? 128 : 170)
            .accessibilityHidden(true)
        }
    }

    private var uploadReceipt: some View {
        let last = lastConfirmation
        let receipt = last?.confirmation
        let job = last.flatMap { item in workspace.jobs.first { $0.id == item.id } }
        let check = last.flatMap { workspace.cloudUploadChecks[$0.id] }
        let warning = receiptWarning(check, receipt: receipt)
        let ink = warning != nil ? Color.orange : (receipt == nil ? Workbench.stone : Workbench.verified)
        return Button {
            if let job { openTransfer(job.id) } else { openTransfers() }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: warning != nil ? "exclamationmark.icloud" : (receipt == nil ? "icloud" : "checkmark.icloud"))
                    .font(.system(size: 19, weight: .medium))
                    .frame(width: 35, height: 35)
                    .foregroundStyle(ink)
                    .background(Circle().fill(ink.opacity(0.07)))
                    .overlay { Circle().inset(by: 1).stroke(ink.opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [2, 2])) }
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(warning ?? (receipt == nil ? "云端上传回执" : (job?.hasConflictCopy == true ? "最近一次冲突副本确认" : "最近一次云端确认")))
                        .font(.caption.weight(.medium)).foregroundStyle(ink)
                    Text(receipt?.name ?? "暂无近期确认记录")
                        .font(.body.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(Workbench.ink)
                    if let receipt {
                        Text("确认于 " + receipt.confirmedAt.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                if let receipt {
                    Path { path in
                        path.move(to: .zero)
                        path.addLine(to: CGPoint(x: 0, y: 33))
                    }
                    .stroke(Workbench.border, style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
                    .frame(width: 1, height: 33).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("确认时大小").font(.caption2).foregroundStyle(.secondary)
                        Text(WorkspaceFormat.bytes(receipt.bytes)).font(.callout.monospacedDigit().weight(.medium))
                            .foregroundStyle(Workbench.ink)
                    }
                    .fixedSize().help("\(receipt.bytes.formatted()) 字节")
                }
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityElement(children: .combine)
        .accessibilityHint(job == nil ? "打开传输队列" : "查看上传详情")
    }

    private func receiptWarning(_ check: UploadCloudCheck?, receipt: UploadConfirmation?) -> String? {
        guard let check, let receipt, check.checkedAt >= receipt.confirmedAt else { return nil }
        switch check.result {
        case .changed: return "复查时云端版本已变化"
        case .missing: return "复查时未找到云端文件"
        case .unavailable: return "暂时无法复查云端文件"
        case .matched, .sizeOnly: return nil
        }
    }

    private func overview(narrow: Bool) -> some View {
        HStack(alignment: .top, spacing: 0) {
            metric("文件传输", divided: false, value: workspace.activeTransferCount == 0 ? "空闲" : "\(workspace.activeTransferCount) 项",
                   symbol: "arrow.up.arrow.down", tint: Workbench.accent,
                   hint: workspace.activeTransferCount == 0 ? "查看传输队列" : "上传 \(workspace.activeUploadCount) · 下载 \(workspace.activeDownloadCount)",
                   action: openTransfers)
            metric("本机缓存", divided: true, value: workspace.combinedCacheUsage.map { WorkspaceFormat.bytes($0.totalBytes) } ?? "—",
                   symbol: "internaldrive", tint: Workbench.storageFreeable,
                   hint: workspace.combinedCacheUsage.map { WorkspaceFormat.bytes($0.reclaimableBytes) + " 可尝试释放" } ?? "查看本机存储",
                   action: openStorage)
            metric("同步问题", divided: true, value: workspace.syncIssues.isEmpty ? "无待处理" : "\(workspace.syncIssues.count) 项",
                   symbol: "exclamationmark.bubble", tint: workspace.syncIssues.isEmpty ? Workbench.stone : .orange,
                   hint: "查看问题与处理记录", action: openIssues)
        }.padding(.horizontal, narrow ? 0 : 4)
            .overlay(alignment: .bottom) { Divider().mochiTrayEdge() }
    }

    private func metric(_ name: String, divided: Bool, value: String, symbol: String, tint: Color, hint: String,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Image(systemName: symbol).foregroundStyle(tint)
                    Text(name).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    Spacer(minLength: 1)
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary).accessibilityHidden(true)
                }
                Text(value).font(.system(size: 19, weight: .medium, design: .rounded)).monospacedDigit()
                    .foregroundStyle(Workbench.ink).lineLimit(1).minimumScaleFactor(0.70)
                Text(hint).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            .padding(.horizontal, 10).padding(.top, 2).padding(.bottom, 11).frame(maxWidth: .infinity, alignment: .leading)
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
                    .mochiSecondaryControl().controlSize(.small)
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
                    .mochiSecondaryControl().controlSize(.small).accessibilityLabel("调整缓存与连接设置").help("偏好设置")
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
