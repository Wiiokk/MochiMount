import AppKit
import SwiftUI

@MainActor struct StatusPanel: View {
    @ObservedObject var cloud: CloudModel
    @ObservedObject var workspace: WorkspaceModel
    @ObservedObject var policy = NetworkPolicy.shared
    @ObservedObject private var backups = BackupCenter.shared
    let open: (String) -> Void
    private var active: [CloudTransferItem] { workspace.unsettled }
    private var issues: Int { workspace.activeIssueCount }
    private var waiting: Int { workspace.reviewIDs.count }
    private var queued: Int { active.filter { $0.state == .queued }.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                CloudBrandMark(side: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(tr("123云盘")).font(Workbench.section)
                    Text(cloud.connectionHealth.title + tr(" · ") + (workspace.finderStatusStale ? tr("进度待更新") : cloud.nativeFinderEnabled ? tr("访达已启用") : tr("访达未启用")))
                        .font(Workbench.meta).foregroundStyle(Workbench.stone)
                }
                Spacer()
                symbol(policy.privateMenu ? "eye.slash" : "eye", policy.privateMenu ? tr("显示菜单栏中的文件名") : tr("隐藏菜单栏中的文件名"), enabled: policy.privateMenu) { policy.privateMenu.toggle() }
                symbol("magnifyingglass", tr("搜索已浏览的文件")) { open("search") }
                symbol("ellipsis.circle", tr("更多操作")) { open("menu") }
            }
            if !cloud.isConfigured {
                Text(tr("先连接 123云盘，再从访达打开文件。"))
                    .font(Workbench.note).foregroundStyle(Workbench.stone)
                Button(tr("设置连接")) { open("connection") }.buttonStyle(MochiButtonStyle())
            } else {
                summary
                notices
                Divider()
                HStack(spacing: 9) {
                    Button { open("transfers") } label: {
                        Label(queued > 0 ? tr("\(queued) 项等待") : tr("传输队列"), systemImage: "arrow.up.arrow.down")
                    }.buttonStyle(.plain).font(Workbench.note)
                    if workspace.hasPanelPause || active.contains(where: { $0.canPause && !$0.awaitingReceipt }) {
                        symbol(workspace.hasPanelPause ? "play.circle" : "pause.circle",
                               workspace.hasPanelPause ? tr("继续刚才暂停的应用任务") : tr("暂停应用传输")) { workspace.togglePanelPause() }
                    }
                    Spacer()
                    if policy.finishing {
                        Button(tr("取消自动退出")) { policy.finishing = false }.mochiSecondaryControl().controlSize(.small)
                    } else {
                        symbol("gearshape", tr("偏好设置")) { open("advanced") }
                    }
                    Button(cloud.nativeFinderEnabled ? tr("打开访达") : tr("我的云盘")) {
                        open(cloud.nativeFinderEnabled ? "finder" : "overview")
                    }.buttonStyle(MochiButtonStyle()).controlSize(.small)
                }
            }
        }
        .frame(width: 344).padding(16)
        .background(.regularMaterial)
    }

    // The same footprint for an idle, waiting or active queue prevents the
    // bottom controls from moving under the pointer when a transfer completes.
    private var summary: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !active.isEmpty {
                TransferInstrument(jobs: active, uploads: workspace.uploadRateHistory, downloads: workspace.downloadRateHistory,
                                   showsChart: true, compact: false, narrow: true)
                ForEach(active.prefix(2)) { item in row(item) }
                Spacer(minLength: 0)
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    Button { open("issues") } label: {
                        HStack(spacing: 6) {
                            let warning = workspace.queueNeedsAttention
                            Label(workspace.queueSummary, systemImage: warning ? "exclamationmark.circle" : "arrow.triangle.2.circlepath")
                                .font(Workbench.label).lineLimit(1)
                                .foregroundStyle(warning ? Workbench.warning : Workbench.ink)
                            Spacer(minLength: 2)
                            Image(systemName: "chevron.right").font(Workbench.meta).foregroundStyle(Workbench.stone)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).help(workspace.queueDetail)
                    Divider()
                    HStack(spacing: 10) {
                        daily(tr("今日上传"), symbol: "arrow.up.right", bytes: workspace.trafficToday.upload)
                        Divider().frame(height: 33)
                        daily(tr("今日下载"), symbol: "arrow.down.left", bytes: workspace.trafficToday.download)
                    }
                }
                .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading).mochiPaper()
            }
        }
        .frame(height: 159, alignment: .topLeading)
    }

    private func daily(_ title: String, symbol: String, bytes: Int64) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: symbol).font(Workbench.note).foregroundStyle(Workbench.stone)
            Text(WorkspaceFormat.bytes(Calendar.current.isDateInToday(workspace.trafficToday.date) ? bytes : 0))
                .font(Workbench.section.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.8)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var notices: some View {
        let backup = backups.overview(for: cloud.savedConnectionID)
        HStack(spacing: 12) {
            if workspace.safetyReason != nil {
                Button(tr("写入已暂停")) { open("trash") }
                    .foregroundStyle(Workbench.warning).help(tr("查看访达写入保护记录"))
            }
            if issues > 0 || workspace.queueNeedsAttention {
                Button(workspace.queueNeedsAttention ? tr("检查后台") : tr("同步问题 \(issues)")) { open("issues") }.foregroundStyle(Workbench.warning)
            }
            if waiting > 0 {
                Button(tr("待核对 \(waiting)")) { open("transfers") }.foregroundStyle(Workbench.warning)
            }
            if backup.active || backup.warning {
                Button(backup.warning ? tr("备份需检查") : tr("正在备份")) { open("backup") }
            }
            if workspace.safetyReason == nil && issues == 0 && !workspace.queueNeedsAttention && waiting == 0 && !backup.active && !backup.warning {
                Button(tr("本机存储")) { open("storage") }
                Spacer()
                if let eta = workspace.pendingEstimate, !active.isEmpty {
                    Text(tr("约剩 ") + eta).foregroundStyle(Workbench.stone)
                } else {
                    Button(tr("连接诊断")) { open("diagnostics") }
                }
            }
        }
        .lineLimit(1).font(Workbench.note.monospacedDigit()).buttonStyle(.plain).frame(height: 22)
    }

    private func symbol(_ icon: String, _ title: String, enabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 14, weight: .medium)).frame(width: 25, height: 26)
                .foregroundStyle(enabled ? Workbench.warning : Workbench.ink).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(title).help(title)
    }
    private func row(_ job: CloudTransferItem) -> some View {
        Button {
            workspace.requestedTransferID = job.id
            open("transfers")
        } label: {
            VStack(spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: job.operationSymbol)
                    Text(policy.privateMenu ? job.operationTitle : job.name)
                        .lineLimit(1).truncationMode(.middle).font(Workbench.note)
                    Spacer(minLength: 4)
                    if job.transfersBytes && job.state == .running && !job.awaitingReceipt,
                       let fraction = TransferReadout.fraction(job) {
                        Text("\(Int((fraction * 100).rounded(.down)))%")
                            .font(Workbench.meta.monospacedDigit()).foregroundStyle(Workbench.stone)
                    }
                    Text(!policy.online && job.state == .queued ? tr("等待网络") : job.stage)
                        .font(Workbench.meta).foregroundStyle(Workbench.stone).fixedSize()
                }
                if job.state == .running && job.transfersBytes {
                    ByteTrack(fraction: job.awaitingReceipt ? nil : TransferReadout.fraction(job),
                              running: true, color: TransferReadout.tint(job))
                }
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

@MainActor struct ReviewQueue: View {
    @ObservedObject var workspace: WorkspaceModel
    @Environment(\.dismiss) private var dismiss
    @ViewState private var checking = false
    @ViewState private var task: Task<Void, Never>?
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(tr("待核对的上传"), systemImage: "checklist").font(Workbench.title)
                Spacer()
                if checking { Button(tr("停止补查")) { task?.cancel() } }
                else { Button(tr("补查所有暂未核实项")) { run() }.disabled(candidates.isEmpty) }
            }
            Text(tr("补查只读取云端版本和大小。内容不一致时，请在访达使用“验证云端副本”。"))
                .font(Workbench.note).foregroundStyle(Workbench.stone)
            List(workspace.reviewRows, id: \.0) { id, name, status in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(name).lineLimit(1).truncationMode(.middle)
                        Text(status.title).font(Workbench.note).foregroundStyle(Workbench.warning)
                    }
                    Spacer()
                    if workspace.checkingUploadIDs.contains(id) { ProgressView().controlSize(.small) }
                    else if workspace.cloudUploadChecks[id]?.result != .contentMismatch {
                        Button(tr("重新核对")) { workspace.checkCloudUpload(id) }.disabled(checking)
                    }
                    if workspace.jobs.contains(where: { $0.id == id }) {
                        Button(tr("定位任务")) { workspace.requestedTransferID = id; dismiss() }
                    }
                }.padding(.vertical, 4)
            }.listStyle(.inset).overlay { if workspace.reviewIDs.isEmpty { Text(tr("没有待核对的上传")).foregroundStyle(.secondary) } }
            HStack {
                Text(tr("\(workspace.reviewIDs.count) 项")).font(Workbench.note)
                Spacer()
                Button(tr("完成")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 570, height: 420).background(Workbench.background)
         .onDisappear { task?.cancel() }
    }
    private var candidates: [UUID] { workspace.reviewIDs.filter { workspace.cloudUploadChecks[$0]?.result == .unavailable } }
    private func run() {
        let key = workspace.deliveryAccount
        let ids = candidates
        checking = true
        task = Task {
            defer { checking = false }
            for id in ids {
                guard !Task.isCancelled, key == workspace.deliveryAccount, NetworkPolicy.shared.online else { break }
                guard workspace.cloudUploadChecks[id]?.result == .unavailable else { continue }
                workspace.checkCloudUpload(id)
                while !Task.isCancelled && workspace.checkingUploadIDs.contains(id) { try? await Task.sleep(for: .milliseconds(250)) }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}
