import AppKit
import SwiftUI

@MainActor struct StatusPanel: View {
    @ObservedObject var cloud: CloudModel
    @ObservedObject var workspace: WorkspaceModel
    @ObservedObject var policy = NetworkPolicy.shared
    @ObservedObject private var backups = BackupCenter.shared
    let open: (String) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduce
    private var active: [CloudTransferItem] { workspace.unsettled }
    private var issues: Int { workspace.syncIssues.count }
    private var waiting: Int { workspace.reviewIDs.count }
    private var queued: Int { active.filter { $0.state == .queued }.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                CloudBrandMark(side: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text("123云盘").font(Workbench.section)
                    Text(cloud.connectionHealth.title + " · " + (cloud.nativeFinderEnabled ? "访达已启用" : "访达未启用"))
                        .font(Workbench.meta).foregroundStyle(Workbench.stone)
                }
                Spacer()
                symbol(policy.privateMenu ? "eye.slash" : "eye", policy.privateMenu ? "显示菜单栏中的文件名" : "隐藏菜单栏中的文件名", enabled: policy.privateMenu) { policy.privateMenu.toggle() }
                symbol("magnifyingglass", "搜索已浏览的文件") { open("search") }
                symbol("ellipsis.circle", "更多操作") { open("menu") }
            }
            let backup = backups.overview(for: cloud.savedConnectionID)
            if backup.active || backup.warning {
                Button { open("backup") } label: {
                    HStack(spacing: 8) {
                        if backup.active { ProgressView().controlSize(.small) }
                        else { Image(systemName: "exclamationmark.triangle").foregroundStyle(Workbench.warning) }
                        Text("文件夹备份").font(Workbench.label)
                        Text(backup.message).font(Workbench.note).foregroundStyle(Workbench.stone)
                        Spacer()
                        Image(systemName: "chevron.right").font(Workbench.meta)
                    }.padding(12).mochiPaper()
                }.buttonStyle(.plain)
            }
            if !active.isEmpty {
                TransferInstrument(jobs: workspace.jobs, uploads: workspace.uploadRateHistory, downloads: workspace.downloadRateHistory,
                                   showsChart: true, compact: false, narrow: true)
                VStack(spacing: 9) {
                    ForEach(active.prefix(3)) { item in
                        row(item)
                    }
                    if active.count > 3 {
                        Button("另外 \(active.count - 3) 项 · 在队列中查看") { open("transfers") }.font(Workbench.meta)
                    }
                }.transition(.opacity)
            } else if !backup.active || waiting + issues > 0 {
                HStack(spacing: 10) {
                    Image(systemName: waiting + issues > 0 ? "exclamationmark.icloud" : "tray")
                        .font(.system(size: 22, weight: .light)).foregroundStyle(waiting + issues > 0 ? Workbench.warning : Workbench.accent)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(waiting + issues > 0 ? "有记录需要查看" : "当前没有正在传输的任务").font(Workbench.label)
                        Text("上传待核对 \(waiting)  ·  同步问题 \(issues)").font(Workbench.meta).foregroundStyle(Workbench.stone)
                    }
                    Spacer()
                    Button("查看") { open(issues > 0 ? "issues" : "transfers") }.mochiSecondaryControl()
                }.padding(12).mochiPaper()
            }
            if let reason = workspace.safetyReason {
                Button { open("trash") } label: {
                    Label(policy.privateMenu ? "暂停写入 · 前往复核" : "暂停写入 · " + reason, systemImage:"lock.shield.fill")
                        .lineLimit(2).font(Workbench.note).foregroundStyle(Workbench.warning)
                }.buttonStyle(.plain)
            }
            if let eta = workspace.pendingEstimate, !active.isEmpty {
                Text("按当前速度估算，约剩 " + eta).font(Workbench.meta).foregroundStyle(Workbench.stone)
            }
            HStack(spacing: 6) {
                tile("tray.and.arrow.up", "整包核对", "delivery")
                tile("externaldrive", "本机存储", "storage")
                tile("clock.arrow.circlepath", "最近删除", "trash")
                tile("stethoscope", "健康检查", "diagnostics")
            }
            if active.isEmpty {
                HStack(spacing: 12) {
                    Text("今日").foregroundStyle(Workbench.stone)
                    Label(WorkspaceFormat.bytes(workspace.trafficToday.upload),systemImage:"arrow.up.right").foregroundStyle(Workbench.accent)
                    Label(WorkspaceFormat.bytes(workspace.trafficToday.download),systemImage:"arrow.down.left").foregroundStyle(Workbench.verified)
                    Spacer(minLength: 2)
                    if let ms = cloud.latencyMS, cloud.connectionHealth == .healthy {
                        Text("\(ms) ms").foregroundStyle(Workbench.stone)
                    }
                }.font(Workbench.note.monospacedDigit()).lineLimit(1)
                if !policy.privateMenu, let key = cloud.savedConnectionID, let root = cloud.finderRoot {
                    let folders = DropDestinations().favorites(for: key)
                    if !folders.isEmpty {
                        HStack(spacing:8) {
                            ForEach(Array(folders.prefix(3)),id:\.self) { parts in
                                Button {
                                    guard let selected = try? DropDestinations.folder(parts,in:root) else { return }
                                    NSWorkspace.shared.open(selected)
                                } label: { Label(parts.last ?? "",systemImage:"folder").lineLimit(1).truncationMode(.middle) }
                                .buttonStyle(.plain).help(parts.joined(separator:"/"))
                            }
                        }.font(Workbench.note)
                    }
                }
            }
            Divider()
            HStack(spacing: 9) {
                Button { open("transfers") } label: {
                    Label(queued > 0 ? "\(queued) 项等待" : "传输队列", systemImage: "arrow.up.arrow.down")
                }.buttonStyle(.plain).font(Workbench.note)
                if workspace.hasPanelPause || active.contains(where: { $0.canPause && !$0.awaitingReceipt }) {
                    symbol(workspace.hasPanelPause ? "play.circle" : "pause.circle",
                           workspace.hasPanelPause ? "继续刚才暂停的应用任务" : "暂停应用传输") { workspace.togglePanelPause() }
                }
                Spacer()
                if policy.finishing {
                    Button("取消完成动作") { policy.finishing = false }.mochiSecondaryControl().controlSize(.small)
                } else {
                    Menu {
                        ForEach(NetworkMode.allCases, id: \.self) { mode in
                            Button(mode.rawValue) { policy.mode = mode }
                        }
                        Divider()
                        Button("网络偏好设置…") { open("advanced") }
                    } label: { Text(policy.effective == .standard ? "策略 · 标准" : policy.effective.rawValue).font(Workbench.meta) }
                        .menuStyle(.borderlessButton).fixedSize().help("应用传输策略")
                }
                Button(cloud.nativeFinderEnabled ? "打开访达" : "我的云盘") {
                    open(cloud.nativeFinderEnabled ? "finder" : "overview")
                }.buttonStyle(MochiButtonStyle()).controlSize(.small)
            }
        }
        .frame(width: 344).padding(16)
        .background(.regularMaterial)
        .animation(reduce ? nil : .easeInOut(duration: 0.22), value: active.isEmpty)
    }

    private func symbol(_ icon: String, _ title: String, enabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 14, weight: .medium)).frame(width: 25, height: 26)
                .foregroundStyle(enabled ? Workbench.warning : Workbench.ink).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(title).help(title)
    }
    private func tile(_ icon: String, _ text: String, _ target: String) -> some View {
        Button { open(target) } label: {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 16)).foregroundStyle(Workbench.accent)
                Text(text).font(Workbench.meta)
            }.frame(maxWidth: .infinity, minHeight: 51).contentShape(Rectangle()).mochiPaper(cornerRadius: 10)
        }.buttonStyle(.plain)
    }
    private func row(_ job: CloudTransferItem) -> some View {
        Button {
            workspace.requestedTransferID = job.id
            open("transfers")
        } label: {
            VStack(spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: job.isUpload ? "arrow.up" : "arrow.down")
                    Text(policy.privateMenu ? (job.isUpload ? "上传文件" : "下载文件") : job.name)
                        .lineLimit(1).truncationMode(.middle).font(Workbench.note)
                    Spacer(minLength: 4)
                    Text(!policy.online && job.state == .queued ? "等待网络" : job.stage)
                        .font(Workbench.meta).foregroundStyle(Workbench.stone).fixedSize()
                }
                if job.state == .running {
                    if job.awaitingReceipt || job.totalBytes == nil {
                        ProgressView().controlSize(.mini).progressViewStyle(.linear)
                    } else {
                        ProgressView(value: TransferReadout.fraction(job) ?? 0).controlSize(.mini).tint(Workbench.verified)
                    }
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
                Label("待核对的上传", systemImage: "checklist").font(Workbench.title)
                Spacer()
                if checking { Button("停止补查") { task?.cancel() } }
                else { Button("补查所有暂未核实项") { run() }.disabled(candidates.isEmpty) }
            }
            Text("补查只读取云端版本和大小。内容不一致时，请在访达使用“验证云端副本”。")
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
                        Button("重新核对") { workspace.checkCloudUpload(id) }.disabled(checking)
                    }
                    if workspace.jobs.contains(where: { $0.id == id }) {
                        Button("定位任务") { workspace.requestedTransferID = id; dismiss() }
                    }
                }.padding(.vertical, 4)
            }.listStyle(.inset).overlay { if workspace.reviewIDs.isEmpty { Text("没有待核对的上传").foregroundStyle(.secondary) } }
            HStack {
                Text("\(workspace.reviewIDs.count) 项").font(Workbench.note)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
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
