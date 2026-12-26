import SwiftUI

private final class SegmentHover: ObservableObject {
    @Published var text: String?
}

struct CacheStorageBar: View {
    let usage: CacheDiskUsage
    var height: CGFloat = 16
    @Environment(\.colorSchemeContrast) private var contrast
    @StateObject private var hover = SegmentHover()

    var body: some View {
        Canvas { context, size in
            let bounds = CGRect(origin: .zero, size: size)
            let outline = Path(roundedRect: bounds, cornerRadius: height / 2)
            context.fill(outline, with: .color(Workbench.border.opacity(0.45)))
            guard usage.totalBytes > 0 else { return }
            context.clip(to: outline)
            let portions: [(Int64, Color)] = [
                (usage.heldBytes, Workbench.storageHeld),
                (usage.reclaimableBytes, Workbench.storageFreeable),
                (usage.protectedBytes, Workbench.storageProtected)
            ]
            var offset: CGFloat = 0
            for (index, portion) in portions.enumerated() where portion.0 > 0 {
                let (bytes, color) = portion
                let width = size.width * CGFloat(Double(bytes) / Double(usage.totalBytes))
                if offset > 0 && width > 1 {
                    context.fill(Path(CGRect(x: offset + 1, y: 0, width: width - 1, height: size.height)), with: .color(color))
                } else {
                    context.fill(Path(CGRect(x: offset, y: 0, width: width, height: size.height)), with: .color(color))
                }
                // Hatching remains legible when the three hues are indistinguishable.
                if height >= 10, index == 2 {
                    context.drawLayer { layer in
                        layer.clip(to: Path(CGRect(x: offset, y: 0, width: width, height: height)))
                        var marks = Path()
                        for x in stride(from: offset, to: offset + width + height, by: 8) {
                            marks.move(to: CGPoint(x: x, y: 0))
                            marks.addLine(to: CGPoint(x: x - height, y: height))
                        }
                        layer.stroke(marks, with: .color(.white.opacity(0.36)), lineWidth: 1)
                    }
                }
                offset += width
            }
            if height >= 10 {
                for step in 1..<10 {
                    let x = (size.width * CGFloat(step) / 10).rounded()
                    context.fill(Path(CGRect(x: x, y: 0, width: 1, height: step == 5 ? 6 : 3)), with: .color(.black.opacity(0.36)))
                }
            }
        }
        .frame(height: height)
        .overlay {
            Capsule().strokeBorder(contrast == .increased ? Color.primary : Workbench.ink.opacity(0.24), lineWidth: 1)
        }
        .overlay {
            if height >= 10 && usage.totalBytes > 0 {
                GeometryReader { bounds in
                    Color.clear.contentShape(Capsule())
                        .onContinuousHover { phase in
                            guard case let .active(point) = phase else { hover.text = nil; return }
                            let ratio = Double(point.x / max(1, bounds.size.width))
                            var offset: Int64 = 0
                            for (name, bytes) in [(tr("长期保留"), usage.heldBytes), (tr("可尝试释放"), usage.reclaimableBytes),
                                                  (tr("受保护"), usage.protectedBytes)] {
                                offset += bytes
                                if bytes > 0, ratio <= Double(offset) / Double(usage.totalBytes) {
                                    let share = (Double(bytes) / Double(usage.totalBytes)).formatted(.percent.precision(.fractionLength(1)))
                                    hover.text = name + tr(" · ") + WorkspaceFormat.bytes(bytes) + tr(" · ") + share
                                    return
                                }
                            }
                        }
                }
            }
        }
        .overlay(alignment: .top) {
            if let hovered = hover.text {
                Text(hovered).font(Workbench.meta).monospacedDigit().padding(.horizontal, 10).padding(.vertical, 4)
                    .background(.regularMaterial, in: Capsule()).overlay { Capsule().strokeBorder(Workbench.border) }
                    .fixedSize().offset(y: -26).allowsHitTesting(false)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tr("本机缓存分布"))
        .accessibilityValue(tr("长期保留 ") + WorkspaceFormat.bytes(usage.heldBytes) + tr("，可尝试释放 ") +
                            WorkspaceFormat.bytes(usage.reclaimableBytes) + tr("，受保护 ") + WorkspaceFormat.bytes(usage.protectedBytes))
    }
}

@MainActor private final class StorageViewState: ObservableObject {
    @Published var selection = Set<UUID>()
    @Published var confirmation = Set<UUID>()
    @Published var showAll = false
    @Published var showProtected = false
}

@MainActor struct CacheUsagePane: View {
    @ObservedObject var workspace: WorkspaceModel
    let account: String?
    let finderEnabled: Bool
    let openSettings: () -> Void
    let openConnection: () -> Void
    let openTransfer: (UUID) -> Void
    @StateObject private var local = StorageViewState()

    private var ready: Set<UUID> {
        Set(workspace.recentUploads.filter { workspace.uploadCopyStatus[$0.id]?.state == .available }.map(\.id))
    }

    private var target: Set<UUID> {
        let selected = local.selection.intersection(ready)
        return local.selection.isEmpty ? ready : selected
    }

    var body: some View {
        Group {
            if account == nil {
                WorkspacePlaceholder(symbol: "internaldrive", title: tr("尚未连接云盘"), detail: tr("连接后可以查看本机用量，并释放最近上传的下载副本。")) {
                    Button(tr("连接管理"), action: openConnection)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .mochiCollectionTray()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        overview
                        if let account, finderEnabled {
                            FinderOfflineCard(account: account).id(account)
                            if let usage = workspace.finderDiskUsage, usage.catalog != nil {
                                CacheCatalogPane(account: account, usage: usage, workspace: workspace).id(account)
                            }
                        }
                        recent
                    }
                    .frame(maxWidth: 930, alignment: .leading)
                    .padding(.horizontal, 24).padding(.top, 14).padding(.bottom, 24)
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .task(id: account) {
            workspace.refreshCacheUsage(ifStale: true)
            workspace.refreshFinderActivity(ifStale: true)
            workspace.refreshRecentUploadCopies()
        }
        .onChange(of: finderEnabled) { _, _ in refresh() }
        .onChange(of: workspace.recentUploads.map(\.id)) { _, _ in workspace.refreshRecentUploadCopies() }
        .onChange(of: ready) { _, ids in local.selection.formIntersection(ids) }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("KCloudOfflineFilesChanged"))) { _ in
            workspace.refreshCacheUsage()
        }
        .alert(tr("校验并释放 \(local.confirmation.count) 个下载副本？"), isPresented: Binding(
            get: { !local.confirmation.isEmpty }, set: { if !$0 { local.confirmation.removeAll() } }), presenting: local.confirmation) { ids in
            Button(tr("取消"), role: .cancel) {}
            Button(tr("开始校验")) {
                workspace.removeRecentUploadCopies(ids)
                local.selection.removeAll()
            }
        } message: { ids in
            let estimate = workspace.recentUploads.filter { ids.contains($0.id) }.reduce(Int64(0)) { sum, row in
                let next = sum.addingReportingOverflow(row.bytes)
                return next.overflow ? Int64.max : next.partialValue
            }
            Text(tr("选中 \(ids.count) 项，其他 \(max(0, workspace.recentUploads.count - ids.count)) 项不处理。预计下载约 \(WorkspaceFormat.bytes(estimate))。逐个核对云端、本机与上传时的 SHA-256，一致后释放对应副本。可随时取消剩余项目。"))
        }
    }

    private var overview: some View {
        let merged = workspace.combinedCacheUsage
        return VStack(alignment: .leading, spacing: 15) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Label(tr("本机缓存占用"), systemImage: "internaldrive")
                        .font(Workbench.section).foregroundStyle(Workbench.ink).accessibilityAddTraits(.isHeader)
                    Text(merged.map { WorkspaceFormat.bytes($0.totalBytes) } ?? "—")
                        .font(.system(size: 33, weight: .medium, design: .rounded)).monospacedDigit()
                        .foregroundStyle(Workbench.ink)
                }
                Spacer(minLength: 4)
                if workspace.cacheUsageBusy { ProgressView().controlSize(.small).accessibilityLabel(tr("正在统计用量")) }
                MochiGlassControls {
                    HStack(spacing: 7) {
                        Button(action: refresh) { Label(tr("刷新"), systemImage: "arrow.clockwise") }
                            .mochiSecondaryControl().disabled(workspace.cacheUsageBusy || workspace.uploadCopiesBusy)
                            .help(tr("刷新本机用量与下载副本"))
                        Button(action: openSettings) { Label(tr("清理策略"), systemImage: "slider.horizontal.3") }
                            .mochiSecondaryControl()
                    }.controlSize(.small)
                }
            }
            if let usage = merged {
                CacheStorageBar(usage: usage, height: 18)
                HStack(alignment: .top, spacing: 10) {
                    datum(tr("长期保留"), usage.heldBytes, Workbench.storageHeld)
                    datum(tr("可尝试释放"), usage.reclaimableBytes, Workbench.storageFreeable)
                    datum(tr("受保护"), usage.protectedBytes, Workbench.storageProtected)
                }
                if usage.protectedBytes > 0 {
                    DisclosureGroup(isExpanded: $local.showProtected) {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(usage.protectedGroups, id: \.reason) { group in
                                HStack {
                                    Text(group.reason)
                                    Spacer()
                                    Text(WorkspaceFormat.bytes(group.bytes)).monospacedDigit()
                                }
                            }
                            Text(tr("完成传输、关闭占用的应用后刷新。尚未确定同步状态的文件会留在本机。"))
                                .foregroundStyle(Workbench.stone)
                        }.font(Workbench.note).padding(.top, 6)
                    } label: {
                        Label(tr("为什么有 \(WorkspaceFormat.bytes(usage.protectedBytes)) 暂时不能释放？"), systemImage: "lock.shield")
                            .font(Workbench.note)
                    }
                }
            }
            Divider().mochiTrayEdge()
            VStack(spacing: 0) {
                sourceRow(tr("访达下载"), symbol: "externaldrive", usage: workspace.finderDiskUsage,
                          missing: finderEnabled ? tr("暂不可读") : tr("访达位置未启用"))
                Divider()
                sourceRow(tr("应用离线副本"), symbol: "arrow.down.to.line", usage: workspace.appDiskUsage, missing: tr("暂不可读"))
            }
            if !workspace.cacheUsageMessage.isEmpty {
                Label(workspace.cacheUsageMessage, systemImage: "info.circle").font(Workbench.note).foregroundStyle(Workbench.stone)
            } else {
                Text(merged?.isPartial == true ? tr("统计包含当前可读取的项目。") : tr("按文件已分配的数据块统计。APFS 共享数据块时，实际腾出的空间由系统计算。"))
                    .font(Workbench.note).foregroundStyle(Workbench.stone)
            }
        }
        .padding(20)
        .mochiPaper()
    }

    private func datum(_ label: String, _ bytes: Int64, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
                Text(label).font(Workbench.note).foregroundStyle(Workbench.stone)
            }
            Text(WorkspaceFormat.bytes(bytes)).font(.callout.weight(.semibold)).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
        .help(bytes.formatted() + tr(" 字节"))
    }

    private func sourceRow(_ title: String, symbol: String, usage: CacheDiskUsage?, missing: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: symbol).foregroundStyle(Workbench.stone).frame(width: 19)
            Text(title).font(.callout.weight(.medium))
            Spacer(minLength: 5)
            if let usage {
                if let free = usage.availableBytes, title == tr("访达下载") || free != workspace.finderDiskUsage?.availableBytes {
                    Text(tr("所在卷可用 \(WorkspaceFormat.bytes(free))")).foregroundStyle(.secondary).font(.caption)
                }
                Text(WorkspaceFormat.bytes(usage.totalBytes)).font(.callout.weight(.medium)).monospacedDigit()
                    .frame(minWidth: 72, alignment: .trailing)
            } else {
                Text(workspace.cacheUsageBusy ? tr("正在读取…") : missing).font(Workbench.note).foregroundStyle(Workbench.stone)
            }
        }.padding(.vertical, 10)
    }

    private var recent: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 9) {
                    recentHeading
                    Spacer(minLength: 10)
                    releaseControls
                }.fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 8) {
                    recentHeading
                    releaseControls
                }
            }
            Divider().mochiTrayEdge()
            if !workspace.uploadCopySummary.isEmpty {
                Label(workspace.uploadCopySummary, systemImage: "info.circle")
                    .font(Workbench.note).foregroundStyle(Workbench.stone).textSelection(.enabled)
            }
            if workspace.recentUploads.isEmpty {
                Label(tr("近 7 天没有已成功上传的文件记录"), systemImage: "tray")
                    .font(.callout).foregroundStyle(.secondary).padding(.vertical, 14)
            } else {
                let shown = local.showAll ? workspace.recentUploads : Array(workspace.recentUploads.prefix(9))
                VStack(spacing: 0) {
                    ForEach(shown) { entry in
                        uploadRow(entry)
                        if entry.id != shown.last?.id { Divider().padding(.leading, 44) }
                    }
                }
                if workspace.recentUploads.count > 9 {
                    Button(local.showAll ? tr("收起") : tr("显示全部 \(workspace.recentUploads.count) 项")) { local.showAll.toggle() }
                        .mochiSecondaryControl().controlSize(.small)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .mochiPaper()
    }

    private var recentHeading: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(tr("最近上传 · 本地副本")).font(Workbench.section).foregroundStyle(Workbench.ink).accessibilityAddTraits(.isHeader)
            let bytes = workspace.recentUploads.filter { target.contains($0.id) }.reduce(Int64(0)) { sum, item in
                let next = sum.addingReportingOverflow(max(0, item.bytes))
                return next.overflow ? Int64.max : next.partialValue
            }
            Text(workspace.uploadCopiesBusy ? tr("正在核对本机副本…") :
                 tr("近 7 天 · 可校验 \(ready.count) 项 · 预计回读 \(WorkspaceFormat.bytes(bytes))"))
                .font(Workbench.note).foregroundStyle(Workbench.stone)
        }
    }

    private var releaseControls: some View {
        HStack(spacing: 8) {
            if workspace.uploadCopiesBusy {
                ProgressView().controlSize(.small)
                if workspace.releasingUploadCopies {
                    Button(tr("取消校验")) { workspace.cancelUploadCopyVerification() }.mochiSecondaryControl()
                } else {
                    Text(tr("检查副本…")).font(Workbench.note).foregroundStyle(Workbench.stone)
                }
            }
            if !local.selection.isEmpty {
                Button(tr("取消选择")) { local.selection.removeAll() }.mochiSecondaryControl()
                    .disabled(workspace.uploadCopiesBusy)
            }
            Button {
                local.confirmation = target
            } label: {
                Label(target.isEmpty ? tr("暂无可释放副本") : tr("校验并释放 \(target.count) 项…"), systemImage: "externaldrive.badge.minus")
            }
            .disabled(target.isEmpty || workspace.uploadCopiesBusy)
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .help(local.selection.isEmpty ? tr("释放当前列表中可处理的 \(ready.count) 个副本（⇧⌘R）") : tr("释放选中的下载副本（⇧⌘R）"))
        }.controlSize(.small)
    }

    private func uploadRow(_ entry: RecentUpload) -> some View {
        let status = workspace.uploadCopyStatus[entry.id]
        return HStack(spacing: 9) {
            Toggle(isOn: Binding(get: { local.selection.contains(entry.id) }, set: { on in
                if on { local.selection.insert(entry.id) } else { local.selection.remove(entry.id) }
            })) { Text(entry.name) }
            .labelsHidden().toggleStyle(.checkbox).accessibilityLabel(tr("选择 \(entry.name)"))
            .disabled(status?.state != .available || workspace.uploadCopiesBusy)
            FileGlyph(name: entry.name, directory: false, side: 20)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.name).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle).help(entry.name)
                if let reason = status?.message, status?.state == .protected || status?.state == .unavailable || status?.state == .retained {
                    Text(reason.contains("文件不存在") || reason.contains("项目不存在") || reason.contains("找不到此文件") ? tr("暂时无法定位本机副本，已跳过。请检查访达中的位置。") : reason).font(Workbench.note).foregroundStyle(Workbench.stone).lineLimit(3).help(reason)
                }
                let origin = entry.isFinder ? tr("访达") : tr("应用离线库")
                let evidence = workspace.uploadStatus(for: entry)
                let verification = evidence?.title ?? tr("历史记录")
                Text([origin, verification, WorkspaceFormat.bytes(entry.bytes),
                      (evidence?.date ?? entry.date).formatted(date: .abbreviated, time: .shortened)].joined(separator: tr(" · ")))
                    .font(Workbench.meta).foregroundStyle(evidence?.needsAttention == true ? Workbench.warning : Workbench.stone).lineLimit(2)
            }
            Spacer(minLength: 4)
            if let status {
                Text(copyLabel(status)).font(.caption).foregroundStyle(status.state == .released ? Workbench.verified : .secondary)
                    .help(status.message ?? copyLabel(status))
            } else { Text(tr("待检查")).font(Workbench.note).foregroundStyle(Workbench.stone) }
            if workspace.jobs.contains(where: { $0.id == entry.id }) {
                Button { openTransfer(entry.id) } label: { Image(systemName: "chevron.right").frame(width: 28, height: 28).contentShape(Rectangle()) }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .help(tr("查看上传确认")).accessibilityLabel(tr("查看 \(entry.name) 的上传确认"))
            }
        }
        .padding(.vertical, 9)
    }

    private func copyLabel(_ state: UploadCopyResult) -> String {
        switch state.state {
        case .available: return WorkspaceFormat.bytes(state.bytes)
        case .cloudOnly: return tr("本机无副本")
        case .retained: return tr("已保留")
        case .protected: return tr("暂缓释放")
        case .unavailable: return tr("暂不可读")
        case .released: return tr("校验一致 · 已释放")
        }
    }

    private func refresh() {
        workspace.refreshCacheUsage()
        workspace.refreshFinderActivity()
        workspace.refreshRecentUploadCopies()
    }
}
