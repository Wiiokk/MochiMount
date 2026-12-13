import SwiftUI

@MainActor
struct MochiVolumeHome: View {
    @ObservedObject var model: CloudModel
    @ObservedObject var workspace: WorkspaceModel
    let openConnection: () -> Void
    let openTransfers: () -> Void
    let openTransfer: (UUID) -> Void
    let openStorage: () -> Void
    let openIssues: () -> Void
    let openSettings: () -> Void
    let requestDisable: () -> Void
    @ViewState private var review = false
    @ViewState private var cacheChange: UUID?

    private var connection: HomeConnection {
        HomeConnection(configured: model.isConfigured, authorizationFailed: model.authorizationFailureDate != nil,
                       needsRepair: model.finderNeedsRepair, registered: model.nativeFinderRegistered,
                       enabled: model.nativeFinderEnabled, health: model.connectionHealth)
    }
    private var disabled: Bool { model.nativeFinderBusy || model.isBusy }
    private var protected: Bool { workspace.safetyReason != nil }
    private var readOnly: Bool { model.actualReadOnly ?? model.savedReadOnly }

    var body: some View {
        GeometryReader { geometry in
            let narrow = geometry.size.width < 680
            let compact = narrow || geometry.size.height < 590
            ScrollView {
                VStack(alignment: .leading, spacing: compact ? 14 : 21) {
                    QueueMessage(workspace: workspace)
                    if model.isConfigured {
                        cover(narrow: narrow, compact: compact)
                        if let protection = workspace.safetyReason {
                            safetyNotice(protection)
                        }
                        HomeAttention(backup: BackupCenter.shared, account: model.savedConnectionID, issues: workspace.syncIssues.count,
                                      checks: workspace.reviewIDs.count, openIssues: openIssues,
                                      review: { review = true }, openBackup: { model.pendingPage = "backup" })
                        HomeUsage(traffic: workspace.trafficToday, usage: workspace.combinedCacheUsage,
                                  scanning: workspace.cacheUsageBusy, compact: compact,
                                  freeBytes: workspace.appDiskUsage?.availableBytes,
                                  reserve: CacheDiskPressure.bytes(model.savedDiskReserveGiB),
                                  openTransfers: openTransfers, openStorage: openStorage)
                        HomeTransfers(workspace: workspace, compact: compact,
                                      openTransfer: openTransfer, openTransfers: openTransfers)
                    } else {
                        welcome(compact: compact)
                    }
                }
                .foregroundStyle(Workbench.ink)
                .frame(maxWidth: 950, alignment: .leading)
                .padding(.horizontal, narrow ? 22 : 34).padding(.top, compact ? 6 : 10).padding(.bottom, 22)
                .frame(maxWidth: .infinity)
            }.mochiScrollEdge()
        }
        .sheet(isPresented: $review) { ReviewQueue(workspace: workspace) }
        .task(id: model.savedConnectionID) {
            guard model.isConfigured else { return }
            if workspace.cacheNeedsRefresh || workspace.combinedCacheUsage == nil { workspace.refreshCacheUsage() }
            workspace.refreshFinderActivity()
            workspace.refreshQuotaIfNeeded()
            await workspace.checkSafety()
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("KCloudOfflineFilesChanged"))) { _ in
            cacheChange = UUID()
        }
        .onChange(of: workspace.activeTransferCount > 0) { _, active in
            cacheChange = active ? nil : UUID()
        }
        .task(id: cacheChange) {
            guard cacheChange != nil, let account = model.savedConnectionID else { return }
            do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
            guard !Task.isCancelled, account == model.savedConnectionID else { return }
            workspace.refreshCacheUsage()
            await workspace.checkSafety()
        }
        .onChange(of: model.nativeFinderEnabled) { _, _ in
            workspace.refreshCacheUsage()
            workspace.refreshFinderActivity()
        }
        .onChange(of: model.connectionHealth) { _, health in
            if health == .healthy { workspace.refreshQuotaIfNeeded() }
        }
    }

    private func primaryAction() {
        switch connection {
        case .setup, .authorize: openConnection()
        case .repair: model.retryNow()
        case .approve, .ready: model.openNativeFinder()
        case .enable: model.mount()
        }
    }

    private var caption: String {
        switch connection {
        case .setup: return "在访达里浏览和管理你的云端文件。"
        case .authorize: return "请在连接管理中重新验证应用密码。"
        case .repair:
            if model.finderNeedsRepair { return "访达位置暂不可用，请重新检查连接。" }
            return model.healthMessage.isEmpty ? "请在连接管理中检查云盘授权。" : model.healthMessage
        case .enable: return "启用后，可在访达侧边栏打开云盘。"
        case .approve: return "在访达的「123云盘」横幅中点按「启用」。"
        case .ready(.offline): return "网络已断开，仍可打开已下载的文件。"
        case .ready(.recovering): return "正在恢复连接，仍可使用本机副本。"
        case .ready(.checking): return "正在检查 WebDAV 服务和访达位置。"
        case .ready:
            var parts = [String]()
            if readOnly { parts.append("只读模式") }
            if let available = workspace.availableBytes, available >= 0, model.connectionHealth == .healthy {
                parts.append("云盘可用 " + WorkspaceFormat.bytes(available))
            } else if let last = model.lastCheck {
                let time = Calendar.current.isDateInToday(last)
                    ? last.formatted(date: .omitted, time: .shortened) : WorkspaceFormat.tableDate(last)
                parts.append("最近检查 " + time)
            }
            if let latency = model.latencyMS, latency >= 0, model.connectionHealth == .healthy {
                parts.append("响应 \(latency) ms")
            }
            return parts.isEmpty ? "已添加到访达侧边栏" : parts.joined(separator: "   ·   ")
        }
    }

    private var status: some View {
        let color = protected || connection.needsAttention ? Workbench.warning :
            (connection == .ready(.healthy) ? Workbench.verified : Workbench.stone)
        return HStack(spacing: 6) {
            if protected {
                Image(systemName: "lock.fill").accessibilityHidden(true)
            } else if connection.needsAttention {
                Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true)
            } else {
                Circle().fill(color).frame(width: 6, height: 6)
            }
            Text(protected ? "写入保护" : connection.label)
        }.font(Workbench.note.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 9).frame(height: 24)
            .background(color.opacity(0.09), in: Capsule())
            .fixedSize()
    }

    private func cover(narrow: Bool, compact: Bool) -> some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: compact ? 8 : 10) {
                HStack(spacing: 12) {
                    Text("123云盘")
                        .font(.system(size: compact ? 29 : 35, weight: .semibold, design: .rounded)).tracking(-0.7)
                        .accessibilityAddTraits(.isHeader)
                    status
                }.fixedSize()
                Text(caption).font(.system(size: 13).monospacedDigit()).foregroundStyle(Workbench.stone)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button(action: primaryAction) {
                        Label(connection.action, systemImage: connection == .authorize ? "key" : "macwindow")
                            .font(.system(size: 13, weight: .semibold))
                    }.buttonStyle(MochiButtonStyle()).controlSize(.large).disabled(disabled)
                    locationMenu
                }.padding(.top, compact ? 5 : 9)
            }.padding(.leading, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
            illustration(width: narrow ? 223 : (compact ? 270 : 342), compact: compact)
        }.padding(.vertical, compact ? 5 : 0)
    }

    private func illustration(width: CGFloat, compact: Bool) -> some View {
        ZStack {
            MochiSky()
            MochiScene(online: !protected && connection == .ready(.healthy), busy: workspace.activeTransferCount > 0)
                .frame(width: width * 0.69)
        }.frame(width: width, height: compact ? 126 : 165)
    }

    private var locationMenu: some View {
        Menu {
            if connection == .repair || connection == .authorize, model.nativeFinderEnabled {
                Button("在访达中打开", systemImage: "folder") { model.openNativeFinder() }
            }
            Button("搜索云盘…", systemImage: "magnifyingglass") { SearchWindow.show(model) }
            Button("整包核对…", systemImage: "checklist") { DeliveryDesk.show(workspace: workspace) }
            Button("历史版本", systemImage: "clock.arrow.circlepath") { model.pendingPage = "versions" }
            Button("自动备份", systemImage: "arrow.triangle.2.circlepath") { model.pendingPage = "backup" }
            Divider()
            Button("健康检查…", systemImage: "stethoscope") { model.pendingPage = "diagnostics" }
            Button("管理连接…", systemImage: "network", action: openConnection)
            Button("偏好设置…", systemImage: "slider.horizontal.3", action: openSettings)
            Button("重新检查位置", systemImage: "arrow.clockwise") { model.refreshNativeFinder() }.disabled(disabled)
            if model.nativeFinderRegistered {
                Divider()
                Button("停用访达位置…", role: .destructive, action: requestDisable).disabled(disabled)
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 20, height: 24)
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.bordered)
        .controlSize(.large).fixedSize()
        .help("云盘工具与连接选项").accessibilityLabel("云盘工具与连接选项")
    }

    private func safetyNotice(_ protection: String) -> some View {
        Button { model.pendingPage = "trash" } label: {
            HStack(spacing: 12) {
                Image(systemName: "lock.shield.fill").font(.title3)
                VStack(alignment: .leading, spacing: 3) {
                    Text("已暂停写入").font(Workbench.label)
                    Text(protection).font(Workbench.note).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Text("复核保护").font(Workbench.label).fixedSize()
                Image(systemName: "chevron.right").font(Workbench.meta)
            }.padding(14).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(Workbench.warning)
            .background(Workbench.warning.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    private func welcome(compact: Bool) -> some View {
        VStack(spacing: compact ? 14 : 22) {
            illustration(width: 354, compact: compact)
            VStack(spacing: 7) {
                Text("把 123云盘放进访达").font(.system(size: compact ? 24 : 28, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("用 123云盘的 WebDAV 应用密码连接，在访达里直接管理文件。")
                    .font(.body).foregroundStyle(Workbench.stone)
            }
            Button(action: openConnection) {
                Label(connection.action, systemImage: "link").font(Workbench.label)
            }.buttonStyle(MochiButtonStyle()).controlSize(.large).disabled(disabled)
            HStack(alignment: .top, spacing: 24) {
                benefit("icloud.and.arrow.down", "按需下载", "打开文件时再下载到本机。")
                benefit("pin", "离线保留", "常用文件可右键长期保留。")
                benefit("checkmark.seal", "上传核对", "查看回执，核对云端内容。")
            }.padding(.top, compact ? 10 : 20)
        }.padding(.top, compact ? 6 : 30).frame(maxWidth: .infinity)
    }

    private func benefit(_ icon: String, _ title: String, _ hint: String) -> some View {
        VStack(spacing: 7) {
            Image(systemName: icon).font(.system(size: 19)).foregroundStyle(Workbench.accent).frame(height: 24)
            Text(title).font(Workbench.label)
            Text(hint).font(Workbench.note).foregroundStyle(Workbench.stone).multilineTextAlignment(.center)
        }.frame(maxWidth: .infinity)
    }
}

private struct HomeAttention: View {
    @ObservedObject var backup: BackupCenter
    let account: String?
    let issues: Int
    let checks: Int
    let openIssues: () -> Void
    let review: () -> Void
    let openBackup: () -> Void

    var body: some View {
        let plans = backup.overview(for: account)
        if issues > 0 || checks > 0 || plans.warning {
            HStack(spacing: 10) {
                Label("需要查看", systemImage: "exclamationmark.circle").font(Workbench.label)
                Spacer(minLength: 0)
                if issues > 0 { Button("同步问题 \(issues)", action: openIssues).mochiSecondaryControl() }
                if checks > 0 { Button("待核对回执 \(checks)", action: review).mochiSecondaryControl() }
                if plans.warning { Button("备份 · " + plans.message, action: openBackup).mochiSecondaryControl() }
            }.foregroundStyle(Workbench.warning)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(Workbench.warning.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

private struct HomeUsage: View {
    let traffic: TrafficDay
    let usage: CacheDiskUsage?
    let scanning: Bool
    let compact: Bool
    let freeBytes: Int64?
    let reserve: Int64
    let openTransfers: () -> Void
    let openStorage: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            daily("今日上传", icon: "arrow.up.right", bytes: traffic.upload, tint: Workbench.accent)
            Divider().frame(height: 39)
            daily("今日下载", icon: "arrow.down.left", bytes: traffic.download, tint: TransferReadout.downloadColor)
            Divider().frame(height: 39)
            disk.frame(width: compact ? 210 : 265)
        }
        .padding(.vertical, compact ? 10 : 15)
        .mochiPaper(cornerRadius: 16)
    }

    private func daily(_ title: String, icon: String, bytes: Int64, tint: Color) -> some View {
        Button(action: openTransfers) {
            HStack(spacing: compact ? 9 : 13) {
                Image(systemName: icon).font(.system(size: 16, weight: .medium))
                    .foregroundStyle(tint).accessibilityHidden(true)
                    .frame(width: compact ? 30 : 36, height: compact ? 30 : 36)
                    .background(tint.opacity(0.10), in: Circle())
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(Workbench.note).foregroundStyle(Workbench.stone)
                    Text(WorkspaceFormat.bytes(trafficForToday(bytes)))
                        .font(.system(size: compact ? 18 : 21, weight: .medium, design: .rounded).monospacedDigit())
                        .lineLimit(1).minimumScaleFactor(0.74)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 52)
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityElement(children: .combine)
            .accessibilityHint("打开传输队列").help("查看传输队列")
    }

    private func trafficForToday(_ bytes: Int64) -> Int64? {
        Calendar.current.isDateInToday(traffic.date) ? bytes : nil
    }

    private var disk: some View {
        Button(action: openStorage) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Text("本机缓存").font(Workbench.note).foregroundStyle(Workbench.stone)
                    Spacer(minLength: 0)
                    Text(WorkspaceFormat.bytes(usage?.totalBytes)).font(Workbench.label.monospacedDigit())
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Workbench.stone).accessibilityHidden(true)
                }
                if let usage {
                    CacheStorageBar(usage: usage, height: 6)
                        .allowsHitTesting(false).accessibilityHidden(true)
                } else {
                    Capsule().fill(Workbench.border.opacity(0.45)).frame(height: 6)
                }
                HStack(spacing: 5) {
                    if lowSpace {
                        Image(systemName: "exclamationmark.triangle").font(Workbench.meta).foregroundStyle(Workbench.warning)
                    } else if !scanning, let usage, !usage.isPartial && usage.reclaimableBytes > 0 {
                        Circle().fill(Workbench.storageFreeable).frame(width: 6, height: 6).accessibilityHidden(true)
                    }
                    Text(diskHint).font(Workbench.meta.monospacedDigit()).foregroundStyle(lowSpace ? Workbench.warning : Workbench.stone)
                }
            }
            .padding(.horizontal, compact ? 15 : 22)
            .frame(maxWidth: .infinity, minHeight: 52)
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityElement(children: .combine)
            .accessibilityHint("打开本机存储").help("查看缓存明细与清理选项")
    }

    private var lowSpace: Bool {
        guard let freeBytes, freeBytes >= 0, !scanning, usage?.isPartial == false else { return false }
        return freeBytes < reserve
    }

    private var diskHint: String {
        if lowSpace { return "磁盘仅余 " + WorkspaceFormat.bytes(freeBytes) }
        if scanning { return "正在统计用量…" }
        guard let usage else { return "暂未获取用量" }
        if usage.isPartial { return "仅统计了部分缓存" }
        return "可尝试释放 " + WorkspaceFormat.bytes(usage.reclaimableBytes)
    }
}
