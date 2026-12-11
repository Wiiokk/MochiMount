import SwiftUI

struct CacheStorageBar: View {
    let usage: CacheDiskUsage
    var height: CGFloat = 16
    @Environment(\.colorSchemeContrast) private var contrast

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
            for (bytes, color) in portions where bytes > 0 {
                let width = size.width * CGFloat(Double(bytes) / Double(usage.totalBytes))
                if offset > 0 && width > 1 {
                    context.fill(Path(CGRect(x: offset + 1, y: 0, width: width - 1, height: size.height)), with: .color(color))
                } else {
                    context.fill(Path(CGRect(x: offset, y: 0, width: width, height: size.height)), with: .color(color))
                }
                offset += width
            }
        }
        .frame(height: height)
        .overlay {
            Capsule().strokeBorder(contrast == .increased ? Color.primary : Workbench.ink.opacity(0.24), lineWidth: 1)
        }
        .accessibilityHidden(true)
    }
}

@MainActor private final class StorageViewState: ObservableObject {
    @Published var selection = Set<UUID>()
    @Published var confirmation = Set<UUID>()
    @Published var showAll = false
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
        return selected.isEmpty ? ready : selected
    }

    var body: some View {
        Group {
            if account == nil {
                WorkspacePlaceholder(symbol: "internaldrive", title: "尚未连接云盘", detail: "连接后可以查看本机用量，并释放最近上传的下载副本。") {
                    Button("连接管理", action: openConnection)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .mochiCollectionTray()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        overview
                        if let account, finderEnabled { FinderOfflineCard(account: account).id(account) }
                        recent
                    }
                    .frame(maxWidth: 930, alignment: .leading)
                    .padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 24)
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .task(id: account) { refresh() }
        .onChange(of: finderEnabled) { _, _ in refresh() }
        .onChange(of: workspace.recentUploads.map(\.id)) { _, _ in workspace.refreshRecentUploadCopies() }
        .onChange(of: ready) { _, ids in local.selection.formIntersection(ids) }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("KCloudOfflineFilesChanged"))) { _ in
            workspace.refreshCacheUsage()
        }
        .alert("校验并释放 \(local.confirmation.count) 个下载副本？", isPresented: Binding(
            get: { !local.confirmation.isEmpty }, set: { if !$0 { local.confirmation.removeAll() } }), presenting: local.confirmation) { ids in
            Button("取消", role: .cancel) {}
            Button("开始校验") {
                workspace.removeRecentUploadCopies(ids)
                local.selection.removeAll()
            }
        } message: { ids in
            let estimate = workspace.recentUploads.filter { ids.contains($0.id) }.reduce(Int64(0)) { sum, row in
                let next = sum.addingReportingOverflow(row.bytes)
                return next.overflow ? Int64.max : next.partialValue
            }
            Text("预计读取约 \(WorkspaceFormat.bytes(estimate)) 云端流量。逐个核对云端、本机与上传时的 SHA-256，一致后释放对应副本。可随时取消剩余项目。")
        }
    }

    private var overview: some View {
        let merged = workspace.combinedCacheUsage
        return VStack(alignment: .leading, spacing: 15) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Label("MochiMount 磁盘占用", systemImage: "internaldrive")
                        .font(.headline).foregroundStyle(Workbench.ink).accessibilityAddTraits(.isHeader)
                    Text(merged.map { WorkspaceFormat.bytes($0.totalBytes) } ?? "—")
                        .font(.system(size: 33, weight: .medium, design: .rounded)).monospacedDigit()
                        .foregroundStyle(Workbench.ink)
                }
                Spacer(minLength: 4)
                if workspace.cacheUsageBusy { ProgressView().controlSize(.small).accessibilityLabel("正在统计用量") }
                MochiGlassControls {
                    HStack(spacing: 7) {
                        Button(action: refresh) { Label("刷新", systemImage: "arrow.clockwise") }
                            .mochiSecondaryControl().disabled(workspace.cacheUsageBusy || workspace.uploadCopiesBusy)
                            .help("刷新本机用量与下载副本")
                        Button(action: openSettings) { Label("清理策略", systemImage: "slider.horizontal.3") }
                            .mochiSecondaryControl()
                    }.controlSize(.small)
                }
            }
            if let usage = merged {
                CacheStorageBar(usage: usage)
                HStack(alignment: .top, spacing: 10) {
                    datum("长期保留", usage.heldBytes, Workbench.storageHeld)
                    datum("可尝试释放", usage.reclaimableBytes, Workbench.storageFreeable)
                    datum("受保护", usage.protectedBytes, Workbench.storageProtected)
                }
            }
            Divider().mochiTrayEdge()
            VStack(spacing: 0) {
                sourceRow("访达下载", symbol: "externaldrive", usage: workspace.finderDiskUsage,
                          missing: finderEnabled ? "暂不可读" : "访达位置未启用")
                Divider()
                sourceRow("应用离线副本", symbol: "arrow.down.to.line", usage: workspace.appDiskUsage, missing: "暂不可读")
            }
            if !workspace.cacheUsageMessage.isEmpty {
                Label(workspace.cacheUsageMessage, systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
            } else {
                Text(merged?.isPartial == true ? "统计包含当前可读取的项目。" : "按文件已分配的数据块统计。APFS 共享数据块时，实际腾出的空间由系统计算。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(18)
        .mochiPaper()
    }

    private func datum(_ label: String, _ bytes: Int64, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
                Text(label).font(.caption).foregroundStyle(.secondary)
            }
            Text(WorkspaceFormat.bytes(bytes)).font(.callout.weight(.semibold)).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
        .help(bytes.formatted() + " 字节")
    }

    private func sourceRow(_ title: String, symbol: String, usage: CacheDiskUsage?, missing: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: symbol).foregroundStyle(Workbench.stone).frame(width: 19)
            Text(title).font(.callout.weight(.medium))
            Spacer(minLength: 5)
            if let usage {
                if let free = usage.availableBytes {
                    Text("所在卷可用 \(WorkspaceFormat.bytes(free))").foregroundStyle(.secondary).font(.caption)
                }
                Text(WorkspaceFormat.bytes(usage.totalBytes)).font(.callout.weight(.medium)).monospacedDigit()
                    .frame(minWidth: 72, alignment: .trailing)
            } else {
                Text(workspace.cacheUsageBusy ? "正在读取…" : missing).font(.caption).foregroundStyle(.secondary)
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
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if workspace.recentUploads.isEmpty {
                Label("近 7 天没有已成功上传的文件记录", systemImage: "tray")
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
                    Button(local.showAll ? "收起" : "显示全部 \(workspace.recentUploads.count) 项") { local.showAll.toggle() }
                        .mochiSecondaryControl().controlSize(.small)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .mochiPaper()
    }

    private var recentHeading: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("最近上传的下载副本").font(.headline).foregroundStyle(Workbench.ink).accessibilityAddTraits(.isHeader)
            Text("近 7 天 · 上传完成后保留在这台 Mac 的可用副本").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var releaseControls: some View {
        HStack(spacing: 8) {
            if workspace.uploadCopiesBusy {
                ProgressView().controlSize(.small)
                if workspace.releasingUploadCopies {
                    Button("取消校验") { workspace.cancelUploadCopyVerification() }.mochiSecondaryControl()
                } else {
                    Text("检查副本…").font(.caption).foregroundStyle(.secondary)
                }
            }
            if !local.selection.isEmpty {
                Button("取消选择") { local.selection.removeAll() }.mochiSecondaryControl()
                    .disabled(workspace.uploadCopiesBusy)
            }
            Button {
                local.confirmation = target
            } label: {
                Label(local.selection.isEmpty ? "批量校验并释放…" : "校验并释放 \(target.count) 项…", systemImage: "externaldrive.badge.minus")
            }
            .disabled(target.isEmpty || workspace.uploadCopiesBusy)
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .help(local.selection.isEmpty ? "释放当前列表中可处理的 \(ready.count) 个副本（⇧⌘R）" : "释放选中的下载副本（⇧⌘R）")
        }.controlSize(.small)
    }

    private func uploadRow(_ entry: RecentUpload) -> some View {
        let status = workspace.uploadCopyStatus[entry.id]
        return HStack(spacing: 9) {
            Toggle(isOn: Binding(get: { local.selection.contains(entry.id) }, set: { on in
                if on { local.selection.insert(entry.id) } else { local.selection.remove(entry.id) }
            })) { Text(entry.name) }
            .labelsHidden().toggleStyle(.checkbox).accessibilityLabel("选择 \(entry.name)")
            .disabled(status?.state != .available || workspace.uploadCopiesBusy)
            FileGlyph(name: entry.name, directory: false, side: 20)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle).help(entry.name)
                if let reason = status?.message, status?.state == .protected || status?.state == .unavailable || status?.state == .retained {
                    Text(reason).font(.caption).foregroundStyle(.secondary).lineLimit(3).help(reason)
                }
                let origin = entry.isFinder ? "访达" : "应用离线库"
                let verification = entry.confirmation == nil ? "历史完成" : "云端已确认"
                Text([origin, verification, WorkspaceFormat.bytes(entry.bytes),
                      entry.date.formatted(date: .abbreviated, time: .shortened)].joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if let status {
                Text(copyLabel(status)).font(.caption).foregroundStyle(status.state == .released ? Workbench.verified : .secondary)
                    .help(status.message ?? copyLabel(status))
            } else { Text("待检查").font(.caption).foregroundStyle(.secondary) }
            if workspace.jobs.contains(where: { $0.id == entry.id }) {
                Button { openTransfer(entry.id) } label: { Image(systemName: "chevron.right") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .help("查看上传确认").accessibilityLabel("查看 \(entry.name) 的上传确认")
            }
        }
        .padding(.vertical, 9)
    }

    private func copyLabel(_ state: UploadCopyResult) -> String {
        switch state.state {
        case .available: return WorkspaceFormat.bytes(state.bytes)
        case .cloudOnly: return "仅云端"
        case .retained: return "已保留"
        case .protected: return "暂缓释放"
        case .unavailable: return "暂不可读"
        case .released: return "校验一致 · 已释放"
        }
    }

    private func refresh() {
        workspace.refreshCacheUsage()
        workspace.refreshFinderActivity()
        workspace.refreshRecentUploadCopies()
    }
}
