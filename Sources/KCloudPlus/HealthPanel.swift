import AppKit
import SwiftUI

@MainActor struct HealthPanel: View {
    @ObservedObject var cloud: CloudModel
    @ObservedObject var workspace: WorkspaceModel
    let navigate: (String) -> Void
    @ObservedObject private var backups = BackupCenter.shared
    @ViewState private var build = tr("尚未检查")
    @ViewState private var buildIssue = false
    @ViewState private var recovery = tr("尚未检查")
    @ViewState private var offline = tr("请在本机存储运行检查")
    @ViewState private var busy = false
    @ViewState private var note = ""
    @ViewState private var reviewing = false
    private var free: Int64? { CacheDiskPressure.available(at: FileManager.default.homeDirectoryForCurrentUser) }
    var body: some View {
        VStack(spacing: 0) {
            row("puzzlepiece.extension", tr("访达扩展"), build, buildIssue, tr("自检")) { BuildInfoPanel.show(model: cloud) }
            row("arrow.triangle.2.circlepath", tr("后台同步"), workspace.queueSummary, workspace.queueNeedsAttention, tr("查看")) {
                navigate("issues")
            }
            let backup = backups.overview(for: cloud.savedConnectionID)
            let protection = workspace.heldDirectoryChildren != nil ? tr("已拦截单个目录删除") : workspace.safetyReason != nil ? tr("已暂停写入") :
                (!cloud.nativeFinderEnabled ? tr("访达未启用") : (workspace.safetyChecked ? tr("未触发暂停") : tr("暂无法核实")))
            row("lock.shield", tr("异常写入保护"), protection,
                workspace.heldDirectoryChildren != nil || workspace.safetyReason != nil || (cloud.nativeFinderEnabled && !workspace.safetyChecked), tr("复核")) { navigate("trash") }
            row("externaldrive.badge.timemachine", tr("文件夹备份"), backup.message, backup.warning, tr("管理")) { navigate("backup") }
            row("checklist", tr("上传回执"), tr("\(workspace.reviewIDs.count) 项待核对"), !workspace.reviewIDs.isEmpty, tr("核对")) { reviewing = true }
            row("timer", tr("三分钟无进度"), tr("\(workspace.stalledTransfers.count) 项"), !workspace.stalledTransfers.isEmpty, tr("查看")) {
                workspace.requestedTransferID = workspace.stalledTransfers.first
                navigate("transfers")
            }
            row("doc.badge.clock", tr("写入恢复记录"), recovery, false, tr("排查")) { navigate("issues") }
            row("checkmark.icloud", tr("本机离线状态"), offline, false, tr("检查")) { navigate("storage") }
            row("internaldrive", tr("本机可用空间"), free.map(WorkspaceFormat.bytes) ?? tr("未知"),
                (free ?? .max) < CacheDiskPressure.bytes(cloud.savedDiskReserveGiB), tr("管理")) { navigate("storage") }
            HStack(spacing: 9) {
                if busy { ProgressView().controlSize(.small) }
                Text(note.isEmpty ? tr("仅检查当前连接。本机无进度也可能是等待服务器确认。") : note)
                    .font(Workbench.meta).foregroundStyle(Workbench.stone).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button(tr("刷新访达")) { Task { await load(refresh: true) } }.disabled(busy || !cloud.nativeFinderEnabled)
                Button(tr("重新检查")) { Task { await load(refresh: false) } }.disabled(busy)
            }.padding(.vertical, 12).mochiSecondaryControl()
        }
        .task(id: cloud.savedConnectionID) { await load(refresh: false) }
        .sheet(isPresented: $reviewing) { ReviewQueue(workspace: workspace) }
    }
    private func row(_ icon: String, _ label: String, _ value: String, _ warn: Bool, _ action: String,
                     perform: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: icon).foregroundStyle(Workbench.accent).frame(width: 19)
                Text(label).font(Workbench.label)
                Spacer(minLength: 8)
                Text(value).font(Workbench.note.monospacedDigit()).foregroundStyle(warn ? Workbench.warning : Workbench.stone)
                    .multilineTextAlignment(.trailing).lineLimit(2)
                Button(action, action: perform).controlSize(.small).mochiSecondaryControl()
            }.padding(.vertical, 9)
            Divider()
        }
    }
    private func load(refresh: Bool) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        build = tr("未启用"); buildIssue = false; recovery = tr("暂不可用"); offline = tr("尚无本机检查记录"); note = ""
        guard let account = cloud.savedConnectionID else { return }
        workspace.recheckFinderQueue()
        await workspace.checkSafety()
        guard account == cloud.savedConnectionID, !Task.isCancelled else { return }
        do {
            let credentials = try cloud.accessCredentials()
            let app = try ProviderRecovery.recordCount(credentials)
            recovery = tr("应用 \(app) 项")
            guard cloud.nativeFinderEnabled else { return }
            if refresh { try await NativeProviderHost.refresh(account: account) }
            let stamp = try await NativeProviderHost.runtimeBuild(account: account)
            guard account == cloud.savedConnectionID, !Task.isCancelled else { return }
            build = stamp?.label ?? tr("未响应")
            let host = MochiBuild(info: Bundle.main.infoDictionary, url: Bundle.main.bundleURL)
            buildIssue = stamp.map { host?.sameRelease(as: $0) != true || !$0.bundleURL.path.hasPrefix(Bundle.main.bundleURL.path + "/") } ?? true
            let state = try await NativeProviderHost.library(account: account, includeIndex: false)
            guard account == cloud.savedConnectionID, !Task.isCancelled else { return }
            if let provider = state.pendingRecovery { recovery = tr("\(app + provider) 项（含正在提交的备份）") }
            let read = try await NativeProviderHost.offlineReadiness(account: account, refresh: false, localOnly: true)
            guard account == cloud.savedConnectionID, !Task.isCancelled else { return }
            if read.scanning { offline = tr("读取中，稍后复查") }
            else if let error = read.error { offline = error }
            else if !read.folders.isEmpty {
                offline = tr("\(read.folders.filter(\.isReady).count) / \(read.folders.count) 个保留项目就绪")
            }
            if refresh { note = tr("已向访达请求重新枚举目录。") }
        } catch {
            guard account == cloud.savedConnectionID, !Task.isCancelled else { return }
            if cloud.nativeFinderEnabled && build == tr("未启用") { build = tr("暂无法核实"); buildIssue = true }
            note = error.localizedDescription
        }
    }
}

@MainActor struct TrafficPanel: View {
    @ObservedObject var cloud: CloudModel
    @ViewState private var week = [TrafficDay]()
    @ViewState private var hover: Date?
    @ViewState private var hasFinder = false
    @ViewState private var revision = 0
    private var stats: TrafficDay {
        if let hover, let day = week.first(where: { $0.date == hover }) { return day }
        var sum = TrafficDay(date: Date())
        week.forEach { sum.add($0) }
        return sum
    }
    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text(hover?.formatted(date: .abbreviated, time: .omitted) ?? tr("七天合计")).font(Workbench.note)
                Text(WorkspaceFormat.bytes(stats.total)).font(Workbench.section.monospacedDigit())
                Spacer()
                Button { revision += 1 } label: { Image(systemName: "arrow.clockwise") }.mochiSecondaryControl().help(tr("更新统计"))
            }
            HStack(alignment: .bottom, spacing: 12) {
                ForEach(week) { day in bar(day) }
            }
            HStack {
                datum(tr("上传"), stats.upload, Workbench.accent)
                Spacer()
                datum(tr("下载"), stats.download, TransferReadout.downloadColor)
                Spacer()
                datum(tr("回读校验"), stats.verification, Workbench.warning)
            }
            Text((hasFinder ? tr("应用与访达") : tr("仅应用")) + tr(" · 自 v0.8 起按任务结束日期估算文件正文流量。未含目录请求、协议开销或意外中止前未记账的数据。"))
                .font(Workbench.meta).foregroundStyle(Workbench.stone).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.vertical, 14)
        .task(id: "\(cloud.savedConnectionID ?? "")-\(revision)") {
            hasFinder = false
            week = []
            guard let key = cloud.savedConnectionID else { return }
            week = TrafficMeter.read(key)
            if cloud.nativeFinderEnabled, let result = try? await NativeProviderHost.library(account: key, includeIndex: false),
               key == cloud.savedConnectionID, !Task.isCancelled {
                week = TrafficMeter.week(TrafficMeter.read(key) + result.traffic)
                hasFinder = true
            }
        }
    }
    private func datum(_ label: String, _ bytes: Int64, _ color: Color) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label).foregroundStyle(Workbench.stone)
            Text(WorkspaceFormat.bytes(bytes)).monospacedDigit()
        }.font(Workbench.note)
    }
    private func bar(_ day: TrafficDay) -> some View {
        let height = 72 / Double(max(1, week.map(\.total).max() ?? 1))
        return VStack(spacing: 6) {
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                Workbench.warning.frame(height: height * Double(day.verification))
                TransferReadout.downloadColor.frame(height: height * Double(day.download))
                Workbench.accent.frame(height: height * Double(day.upload))
            }.frame(maxWidth: 48).frame(height: 72)
                .background(Workbench.binder).clipShape(RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(hover == day.date ? Workbench.accent : Color.clear))
            Text(day.date, format: .dateTime.month(.twoDigits).day(.twoDigits)).font(Workbench.meta.monospacedDigit())
        }.frame(maxWidth: .infinity).contentShape(Rectangle())
        .onHover { inside in if inside { hover = day.date } else if hover == day.date { hover = nil } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tr("\(day.date.formatted(date: .numeric, time: .omitted))，上传 \(WorkspaceFormat.bytes(day.upload))，下载 \(WorkspaceFormat.bytes(day.download))，校验 \(WorkspaceFormat.bytes(day.verification))"))
    }
}
