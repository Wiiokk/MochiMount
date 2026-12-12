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
    private var repairNeeded: Bool { model.authorizationFailureDate != nil || model.finderNeedsRepair || model.connectionHealth == .needsAttention }
    private var primaryTitle: String {
        if !model.isConfigured { return "连接 123云盘" }
        if model.authorizationFailureDate != nil { return "重新验证授权" }
        if repairNeeded { return "重新检查连接" }
        if waitingForFinder { return "前往访达启用" }
        return model.nativeFinderEnabled ? "在访达中打开" : "启用访达位置"
    }
    private var stateTitle: String {
        if model.finderNeedsRepair { return "访达位置需要修复" }
        if repairNeeded { return "连接需要处理" }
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
        if repairNeeded { return Workbench.warning }
        if model.nativeFinderEnabled && model.connectionHealth == .healthy { return Workbench.verified }
        return Workbench.stone
    }
    private var hint: String {
        if !model.isConfigured { return "连接 WebDAV 账号后，可在访达侧边栏打开云盘。" }
        if model.finderNeedsRepair { return "请重新检查访达位置。若仍无法使用，请在连接管理中更新授权。" }
        if repairNeeded { return model.healthMessage.isEmpty ? "请在连接管理中检查云盘授权。" : model.healthMessage }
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
    @ViewState private var review = false
    private var currentTransfer: CloudTransferItem? {
        workspace.jobs.first { $0.state == .running } ?? workspace.jobs.first { $0.state == .queued }
    }
    private var needsAttention: Bool { !workspace.syncIssues.isEmpty || !workspace.reviewIDs.isEmpty }

    private func primaryAction() {
        if !model.isConfigured || model.authorizationFailureDate != nil { openConnection() }
        else if repairNeeded { model.retryNow() }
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
                .padding(.horizontal, narrow ? 20 : 24).padding(.top, narrow ? 16 : 20).padding(.bottom, 32)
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
        let margin: CGFloat = narrow ? 16 : 20
        let outline = RoundedRectangle(cornerRadius: 13, style: .continuous)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Circle().fill(stateColor).frame(width: 7, height: 7)
                    .overlay(Circle().strokeBorder(.primary.opacity(0.18), lineWidth: 0.7))
                    .accessibilityHidden(true)
                Text(stateTitle).font(Workbench.meta.weight(.semibold))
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
                    Group {
                        if let job = currentTransfer { activeTransfer(job) }
                        else if needsAttention { attentionRow }
                        else { uploadReceipt }
                    }
                    .sheet(isPresented: $review) { ReviewQueue(workspace: workspace) }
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
                    .font(.custom("Songti SC", fixedSize: narrow ? 32 : 36).weight(.bold))
                    .foregroundStyle(Workbench.ink).accessibilityAddTraits(.isHeader)
                Text(hint).font(Workbench.note).foregroundStyle(Workbench.stone)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 3)
                HStack(spacing: 8) {
                    Button(action: primaryAction) {
                        Label(primaryTitle, systemImage: model.isConfigured ? "arrow.up.forward.square" : "link")
                    }
                    .buttonStyle(MochiButtonStyle()).controlSize(.large).disabled(disabled)
                    if model.isConfigured {
                        Menu {
                            if repairNeeded && model.nativeFinderEnabled {
                                Button("在访达中打开", systemImage: "folder") { model.openNativeFinder() }
                            }
                            Button("搜索云盘…", systemImage: "magnifyingglass") { SearchWindow.show(model) }
                            Button("整包核对…", systemImage: "checklist") { DeliveryDesk.show(workspace: workspace) }
                            Button("健康检查…", systemImage: "stethoscope") { model.pendingPage = "diagnostics" }
                            Divider()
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

    private func activeTransfer(_ job: CloudTransferItem) -> some View {
        Button { openTransfer(job.id) } label: {
            HStack(spacing: 12) {
                FileGlyph(name: job.name, directory: job.isFolderTransfer, side: 28)
                VStack(alignment: .leading, spacing: 4) {
                    Text(job.name).font(Workbench.label).lineLimit(1).truncationMode(.middle)
                    Text(job.stage).lineLimit(1)
                        .font(Workbench.note).foregroundStyle(Workbench.stone)
                }.frame(maxWidth: .infinity, alignment: .leading)
                TransferMeter(job: job, compact: true).frame(maxWidth: 230)
                Image(systemName: "chevron.right").font(Workbench.meta).foregroundStyle(Workbench.stone)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).help("查看当前传输").accessibilityElement(children: .combine)
    }

    private var attentionRow: some View {
        let issues = workspace.syncIssues.count
        let checks = workspace.reviewIDs.count
        return HStack(spacing: 12) {
            Image(systemName: "exclamationmark.icloud").font(.system(size: 17, weight: .medium))
                .foregroundStyle(Workbench.warning).frame(width: 32, height: 32)
                .background(Circle().fill(Workbench.warning.opacity(0.08))).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("需要查看").font(Workbench.label)
                Text("同步问题 \(issues)  ·  上传待核对 \(checks)").font(Workbench.note.monospacedDigit())
                    .foregroundStyle(Workbench.stone)
            }.frame(maxWidth: .infinity, alignment: .leading)
            if issues > 0 { Button("查看问题", action: openIssues).mochiSecondaryControl() }
            if checks > 0 { Button("核对回执") { review = true }.mochiSecondaryControl() }
        }
    }

    private var uploadReceipt: some View {
        let last = lastConfirmation
        let job = last.flatMap { item in workspace.jobs.first { $0.id == item.id } }
        let status = last.flatMap { workspace.uploadStatus(for: $0) }
        let warning = status?.needsAttention == true || job?.needsFileReview == true
        let ink = warning ? Workbench.warning : (status == nil ? Workbench.stone : Workbench.verified)
        return Button {
            if let job { openTransfer(job.id) }
            else if last != nil { openStorage() }
            else { openTransfers() }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: warning ? "exclamationmark.icloud" : (status == nil ? "icloud" : "checkmark.icloud"))
                    .font(.system(size: 17, weight: .medium)).frame(width: 32, height: 32)
                    .foregroundStyle(ink)
                    .background(Circle().fill(ink.opacity(0.07)))
                    .overlay { Circle().inset(by: 1).stroke(ink.opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [2, 2])) }
                    .accessibilityHidden(true)
                if let last, let status {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(last.name).font(Workbench.label).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(Workbench.ink).help(last.name)
                        Text(status.detail).font(Workbench.meta).lineLimit(1)
                            .foregroundStyle(Workbench.stone).help(status.detail)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .trailing, spacing: 3) {
                        Text(status.needsAttention ? status.title : (job?.reviewTitle ?? status.title))
                            .font(Workbench.note.weight(.semibold)).foregroundStyle(ink)
                        Text(WorkspaceFormat.date(status.date))
                            .font(Workbench.meta.monospacedDigit()).foregroundStyle(Workbench.stone)
                    }.fixedSize()
                } else {
                    Text("上传后可在这里查看云端回执").font(Workbench.note)
                        .foregroundStyle(Workbench.stone).frame(maxWidth: .infinity, alignment: .leading)
                }
                Image(systemName: "chevron.right").font(Workbench.meta.weight(.semibold)).foregroundStyle(Workbench.stone)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityElement(children: .combine)
        .accessibilityHint(job != nil ? "查看上传详情" : (last == nil ? "打开传输队列" : "查看最近上传"))
    }

    private func overview(narrow: Bool) -> some View {
        let waiting = workspace.reviewIDs.count
        let queued = workspace.unsettled.count - workspace.activeTransferCount
        return HStack(alignment: .top, spacing: 0) {
            metric("文件传输", divided: false, value: workspace.activeTransferCount == 0 ? (queued > 0 ? "\(queued) 项等待" : (waiting > 0 ? "待核对" : "空闲")) : "\(workspace.activeTransferCount) 项",
                   symbol: "arrow.up.arrow.down", tint: Workbench.accent,
                   hint: workspace.activeTransferCount == 0 ? (waiting == 0 ? "查看传输队列" : "\(waiting) 项回执待核对") : "上传 \(workspace.activeUploadCount) · 下载 \(workspace.activeDownloadCount)",
                   action: openTransfers)
            metric("本机缓存", divided: true, value: workspace.combinedCacheUsage.map { WorkspaceFormat.bytes($0.totalBytes) } ?? "—",
                   symbol: "internaldrive", tint: Workbench.storageFreeable,
                   hint: workspace.combinedCacheUsage.map { WorkspaceFormat.bytes($0.reclaimableBytes) + " 可尝试释放" } ?? "查看本机存储",
                   action: openStorage)
            metric("同步问题", divided: true, value: workspace.syncIssues.isEmpty ? "无待处理" : "\(workspace.syncIssues.count) 项",
                   symbol: "exclamationmark.bubble", tint: workspace.syncIssues.isEmpty ? Workbench.stone : Workbench.warning,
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
                    Text(name).font(Workbench.note.weight(.medium)).foregroundStyle(Workbench.stone)
                    Spacer(minLength: 1)
                    Image(systemName: "chevron.right").font(Workbench.meta).foregroundStyle(.tertiary).accessibilityHidden(true)
                }
                Text(value).font(.system(size: 19, weight: .medium, design: .rounded)).monospacedDigit()
                    .foregroundStyle(Workbench.ink).lineLimit(1).minimumScaleFactor(0.70)
                Text(hint).font(Workbench.meta).foregroundStyle(Workbench.stone).lineLimit(1).truncationMode(.middle)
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
                Text("最近活动").font(Workbench.section).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(action: openTransfers) { Label("查看全部", systemImage: "arrow.right") }
                    .mochiSecondaryControl().controlSize(.small)
            }
            let featured = currentTransfer?.id ?? (needsAttention ? nil : lastConfirmation?.id)
            let jobs = Array(workspace.jobs.lazy.filter { $0.id != featured }.prefix(4))
            if jobs.isEmpty {
                Label(featured == nil ? "暂无传输记录" : "暂无其他记录", systemImage: "tray").font(.callout).foregroundStyle(Workbench.stone)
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
                FileGlyph(name: job.name, directory: job.isFolderTransfer, side: 23)
                VStack(alignment: .leading, spacing: 3) {
                    Text(job.name).font(Workbench.label).lineLimit(1).truncationMode(.middle)
                    let direction = job.isUpload ? "上传" : "下载"
                    Text(direction + " · " + job.date.formatted(date: .abbreviated, time: .shortened))
                        .font(Workbench.meta).foregroundStyle(Workbench.stone).lineLimit(1)
                }
                Spacer(minLength: 5)
                if job.state == .running, let total = job.totalBytes, total > 0 {
                    let percent = Int((min(1, Double(job.bytesDone) / Double(total)) * 100).rounded(.down))
                    Text(job.isUpload && percent == 100 ? "等待云端确认" : "\(percent)%").monospacedDigit()
                        .font(Workbench.note).foregroundStyle(Workbench.stone)
                } else {
                    let status = workspace.uploadStatus(for: job)
                    let warning = status?.needsAttention == true || job.state == .failed || job.needsFileReview
                    Text(activityStatus(job, status: status)).font(Workbench.meta)
                        .foregroundStyle(warning ? Workbench.warning : (status == nil ? Workbench.stone : Workbench.verified))
                        .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                }
                Image(systemName: "chevron.right").font(Workbench.meta).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            .padding(.vertical, 8).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func activityStatus(_ job: CloudTransferItem, status: UploadStatus?) -> String {
        switch job.state {
        case .queued: return "等待中"
        case .running: return "传输中"
        case .paused: return "已暂停"
        case .succeeded:
            if let status, status.needsAttention { return status.title }
            return job.reviewTitle ?? status?.title ?? "已完成"
        case .failed: return "需处理"
        case .cancelled: return "已取消"
        }
    }

    private var volumeStatus: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("连接与存储").font(Workbench.section).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(action: openSettings) { Image(systemName: "slider.horizontal.3") }
                    .mochiSecondaryControl().controlSize(.small).accessibilityLabel("调整缓存与连接设置").help("偏好设置")
            }
            VStack(alignment: .leading, spacing: 8) {
                detail("云端连接", model.connectionHealth.title)
                detail("访达位置", model.finderNeedsRepair ? "需要修复" : (model.nativeFinderEnabled ? "已启用" : "未启用"))
                detail("最近检查", model.lastCheck?.formatted(date: .abbreviated, time: .shortened) ?? "尚未检查")
                detail("闲置下载", model.savedFinderCacheHours == 24 ? "保留 24 小时" : "保留 \(model.savedFinderCacheHours / 24) 天")
                if let usage = workspace.combinedCacheUsage {
                    Divider().mochiTrayEdge()
                    detail("可尝试释放", WorkspaceFormat.bytes(usage.reclaimableBytes))
                    detail("保留与保护", WorkspaceFormat.bytes(usage.heldBytes + usage.protectedBytes))
                }
            }
            .padding(11).background(Workbench.inset, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private func detail(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(label).foregroundStyle(Workbench.stone).layoutPriority(1)
            Spacer(minLength: 3)
            Text(value).monospacedDigit().foregroundStyle(Workbench.ink).lineLimit(1)
        }
        .font(Workbench.note)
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
