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
            // Continuous layout: a one-point resize must not replace a whole
            // dashboard or move the current scroll position to another row.
            let width = min(1018, geometry.size.width)
            let inset = min(34, max(20, (width - 400) / 13))
            let artWidth = min(344, max(196, width * 0.39 - 16))
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    QueueMessage(workspace: workspace, showFinderWarning: false)
                    if model.isConfigured {
                        cover(artWidth: artWidth)
                        if let message = model.detachFailure {
                            Label(tr("停用未完成。\(message)"), systemImage: "exclamationmark.triangle")
                                .font(Workbench.note).foregroundStyle(Workbench.ink)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let protection = workspace.safetyReason {
                            safetyNotice(protection)
                        }
                        if workspace.queueNeedsAttention || (workspace.finderQueue.report?.pending ?? 0) > 0 {
                            Button(action: openIssues) {
                                HStack(spacing: 11) {
                                    Image(systemName: workspace.queueNeedsAttention ? "exclamationmark.circle" : "arrow.triangle.2.circlepath")
                                        .foregroundStyle(workspace.queueNeedsAttention ? Workbench.warning : Workbench.accent)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(workspace.queueSummary).font(Workbench.label)
                                        Text(workspace.queueDetail).font(Workbench.note).foregroundStyle(Workbench.stone).lineLimit(2)
                                    }
                                    Spacer(minLength: 8)
                                    Image(systemName: "chevron.right").font(Workbench.meta).foregroundStyle(Workbench.stone)
                                }.padding(14).mochiPaper().contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                        HomeAttention(backup: BackupCenter.shared, account: model.savedConnectionID, issues: workspace.activeIssueCount,
                                      checks: workspace.reviewIDs.count, openIssues: openIssues,
                                      review: { review = true }, openBackup: { model.pendingPage = "backup" })
                        HomeUsage(traffic: workspace.trafficToday, usage: workspace.combinedCacheUsage,
                                  scanning: workspace.cacheUsageBusy,
                                  freeBytes: workspace.appDiskUsage?.availableBytes,
                                  reserve: CacheDiskPressure.bytes(model.savedDiskReserveGiB),
                                  openTransfers: openTransfers, openStorage: openStorage)
                        HomeTransfers(workspace: workspace,
                                      openTransfer: openTransfer, openTransfers: openTransfers)
                    } else {
                        welcome
                    }
                }
                .foregroundStyle(Workbench.ink)
                .frame(maxWidth: 950, alignment: .leading)
                .padding(.horizontal, inset).padding(.top, 8).padding(.bottom, 22)
                .frame(maxWidth: .infinity)
            }.mochiScrollEdge()
        }
        .sheet(isPresented: $review) { ReviewQueue(workspace: workspace) }
        .task(id: model.savedConnectionID) {
            guard model.isConfigured else { return }
            workspace.refreshCacheUsage(ifStale: true)
            workspace.refreshFinderActivity(ifStale: true)
            workspace.refreshQuotaIfNeeded()
            await workspace.checkSafety(ifStale: true)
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
        case .setup: return tr("在访达里浏览和管理你的云端文件。")
        case .authorize: return tr("请在连接管理中重新验证应用密码。")
        case .repair:
            if model.finderNeedsRepair { return tr("访达位置暂不可用，请重新检查连接。") }
            return model.healthMessage.isEmpty ? tr("请在连接管理中检查云盘授权。") : model.healthMessage
        case .enable: return tr("启用后，可在访达侧边栏打开云盘。")
        case .approve: return tr("在访达的「123云盘」横幅中点按「启用」。")
        case .ready(.offline): return tr("网络已断开，仍可打开已下载的文件。")
        case .ready(.recovering): return tr("正在恢复连接，仍可使用本机副本。")
        case .ready(.checking): return tr("正在检查 WebDAV 服务和访达位置。")
        case .ready:
            if workspace.finderStatusStale { return tr("保留上次传输记录，正在自动重试。") }
            var parts = [String]()
            if readOnly { parts.append(tr("只读模式")) }
            if let available = workspace.availableBytes, available >= 0, model.connectionHealth == .healthy {
                parts.append(tr("云盘可用 ") + WorkspaceFormat.bytes(available))
            } else if let last = model.lastCheck {
                let time = Calendar.current.isDateInToday(last)
                    ? last.formatted(date: .omitted, time: .shortened) : WorkspaceFormat.tableDate(last)
                parts.append(tr("最近检查 ") + time)
            }
            if let latency = model.latencyMS, latency >= 0, model.connectionHealth == .healthy {
                parts.append(tr("响应 \(latency) ms"))
            }
            return parts.isEmpty ? tr("已添加到访达侧边栏") : parts.joined(separator: tr("   ·   "))
        }
    }

    private var status: some View {
        let stale = workspace.finderStatusStale && connection == .ready(.healthy)
        let color = protected || stale || connection.needsAttention ? Workbench.warning :
            (connection == .ready(.healthy) ? Workbench.verified : Workbench.stone)
        return HStack(spacing: 6) {
            if protected {
                Image(systemName: "lock.fill").accessibilityHidden(true)
            } else if connection.needsAttention {
                Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true)
            } else {
                Circle().fill(color).frame(width: 6, height: 6)
            }
            Text(protected ? tr("写入保护") : stale ? tr("进度待更新") : connection.label)
        }.font(Workbench.note.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 9).frame(height: 24)
            .background(color.opacity(0.09), in: Capsule())
            .fixedSize()
    }

    private func cover(artWidth: CGFloat) -> some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 12) {
                    Text(tr("123云盘"))
                        .font(.system(size: 31, weight: .semibold, design: .rounded)).tracking(-0.7)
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
                }.padding(.top, 7)
            }.padding(.leading, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
            illustration(width: artWidth)
        }.padding(.vertical, 4)
    }

    private func illustration(width: CGFloat) -> some View {
        ZStack {
            MochiSky()
            MochiScene(online: !protected && connection == .ready(.healthy))
                .frame(width: width * 0.69)
        }.frame(width: width, height: max(124, width * 0.47))
    }

    private var locationMenu: some View {
        Menu {
            if connection == .repair || connection == .authorize, model.nativeFinderEnabled {
                Button(tr("在访达中打开"), systemImage: "folder") { model.openNativeFinder() }
            }
            Button(tr("健康检查…"), systemImage: "stethoscope") { model.pendingPage = "diagnostics" }
            Button(tr("管理连接…"), systemImage: "network", action: openConnection)
            Button(tr("偏好设置…"), systemImage: "slider.horizontal.3", action: openSettings)
            Button(tr("重新检查位置"), systemImage: "arrow.clockwise") {
                workspace.refreshFinderActivity()
                model.refreshNativeFinder()
            }.disabled(disabled)
            if model.nativeFinderRegistered {
                Divider()
                Button(tr("停用访达位置…"), role: .destructive, action: requestDisable).disabled(disabled)
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 20, height: 24)
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.bordered)
        .controlSize(.large).fixedSize()
        .help(tr("云盘工具与连接选项")).accessibilityLabel(tr("云盘工具与连接选项"))
    }

    private func safetyNotice(_ protection: String) -> some View {
        Button { model.pendingPage = "trash" } label: {
            HStack(spacing: 12) {
                Image(systemName: "lock.shield.fill").font(.title3)
                VStack(alignment: .leading, spacing: 3) {
                    Text(tr("已暂停写入")).font(Workbench.label)
                    Text(protection).font(Workbench.note).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Text(tr("复核保护")).font(Workbench.label).fixedSize()
                Image(systemName: "chevron.right").font(Workbench.meta)
            }.padding(14).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(Workbench.warning)
            .background(Workbench.warning.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    private var welcome: some View {
        VStack(spacing: 18) {
            illustration(width: 314)
            VStack(spacing: 7) {
                Text(tr("把 123云盘放进访达")).font(.system(size: 26, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(tr("用 123云盘的 WebDAV 应用密码连接，在访达里直接管理文件。"))
                    .font(.body).foregroundStyle(Workbench.stone)
            }
            Button(action: openConnection) {
                Label(connection.action, systemImage: "link").font(Workbench.label)
            }.buttonStyle(MochiButtonStyle()).controlSize(.large).disabled(disabled)
            HStack(alignment: .top, spacing: 24) {
                benefit("icloud.and.arrow.down", tr("按需下载"), tr("打开文件时再下载到本机。"))
                benefit("pin", tr("离线保留"), tr("常用文件可右键长期保留。"))
                benefit("checkmark.seal", tr("上传核对"), tr("查看回执，核对云端内容。"))
            }.padding(.top, 14)
        }.padding(.top, 12).frame(maxWidth: .infinity)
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
                Label(issues > 0 ? tr("同步仍有待处理项") : tr("请核对传输结果"), systemImage: "exclamationmark.circle").font(Workbench.label)
                Spacer(minLength: 0)
                if issues > 0 { Button(tr("同步问题 \(issues)"), action: openIssues).mochiSecondaryControl() }
                if checks > 0 { Button(tr("待核对回执 \(checks)"), action: review).mochiSecondaryControl() }
                if plans.warning { Button(tr("查看备份"), action: openBackup).mochiSecondaryControl().help(plans.message) }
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
    let freeBytes: Int64?
    let reserve: Int64
    let openTransfers: () -> Void
    let openStorage: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            daily(tr("今日上传"), icon: "arrow.up.right", bytes: traffic.upload, tint: Workbench.accent)
            Divider().frame(height: 39)
            daily(tr("今日下载"), icon: "arrow.down.left", bytes: traffic.download, tint: TransferReadout.downloadColor)
            Divider().frame(height: 39)
            disk.frame(minWidth: 205, maxWidth: 262)
        }
        .padding(.vertical, 12)
        .mochiPaper(cornerRadius: 16)
    }

    private func daily(_ title: String, icon: String, bytes: Int64, tint: Color) -> some View {
        Button(action: openTransfers) {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: 16, weight: .medium))
                    .foregroundStyle(tint).accessibilityHidden(true)
                    .frame(width: 32, height: 32)
                    .background(tint.opacity(0.10), in: Circle())
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(Workbench.note).foregroundStyle(Workbench.stone)
                    Text(WorkspaceFormat.bytes(trafficForToday(bytes)))
                        .font(.system(size: 19, weight: .medium, design: .rounded).monospacedDigit())
                        .lineLimit(1).minimumScaleFactor(0.74)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 52)
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityElement(children: .combine)
            .accessibilityHint(tr("打开传输队列")).help(tr("查看传输队列"))
    }

    private func trafficForToday(_ bytes: Int64) -> Int64? {
        Calendar.current.isDateInToday(traffic.date) ? bytes : nil
    }

    private var disk: some View {
        Button(action: openStorage) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Text(tr("本机缓存")).font(Workbench.note).foregroundStyle(Workbench.stone)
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
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: 52)
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityElement(children: .combine)
            .accessibilityHint(tr("打开本机存储")).help(tr("查看缓存明细与清理选项"))
    }

    private var lowSpace: Bool {
        guard let freeBytes, freeBytes >= 0, !scanning, usage?.isPartial == false else { return false }
        return freeBytes < reserve
    }

    private var diskHint: String {
        if lowSpace { return tr("磁盘仅余 ") + WorkspaceFormat.bytes(freeBytes) }
        if scanning { return tr("正在统计用量…") }
        guard let usage else { return tr("暂未获取用量") }
        if usage.isPartial { return tr("仅统计了部分缓存") }
        return tr("可尝试释放 ") + WorkspaceFormat.bytes(usage.reclaimableBytes)
    }
}
