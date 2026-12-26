import AppKit
import SwiftUI

@MainActor struct BackupPane: View {
    @ObservedObject var workspace: WorkspaceModel
    @ObservedObject private var center: BackupCenter = .shared
    @ObservedObject private var network: NetworkPolicy = .shared
    @ViewState private var editing: BackupRule?
    @ViewState private var removing: BackupRule?
    @ViewState private var creating = false
    private var plans: [BackupRule] { center.rules.filter { $0.account == workspace.deliveryAccount } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 16) {
                    BackupEmblem(active: center.busy)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(tr("文件夹备份")).font(Workbench.title).accessibilityAddTraits(.isHeader)
                        Text(tr("只追加变化的文件。本机删除后，云端版本仍保留。"))
                            .font(Workbench.note).foregroundStyle(Workbench.stone).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 4)
                    Button(tr("新建计划…"), systemImage: "plus") { creating = true }.buttonStyle(MochiButtonStyle())
                        .disabled(workspace.deliveryRoot == nil || !center.storageIssue.isEmpty)
                }.padding(18).mochiPaper(cornerRadius: 16)

                if !center.storageIssue.isEmpty {
                    Label(center.storageIssue, systemImage: "exclamationmark.triangle").foregroundStyle(Workbench.warning)
                } else if !center.notice.isEmpty {
                    Text(center.notice).font(Workbench.note).foregroundStyle(Workbench.stone)
                }
                if plans.isEmpty {
                    VStack(alignment: .leading, spacing: 15) {
                        guide("folder.badge.plus", tr("选择本机文件夹"), tr("支持本机目录和外接硬盘。只读取你授权的目录。"))
                        Divider()
                        guide("clock.badge.checkmark", tr("设置运行条件"), tr("选择手动、定时、修改后检查或接入磁盘时备份。"))
                        Divider()
                        guide("checkmark.shield", tr("回读校验，保留旧版"), tr("新增文件按批次保存到 123 云盘，回读 SHA-256 会产生等量下载流量。"))
                    }.padding(18).mochiPaper()
                    if workspace.deliveryRoot == nil {
                        Label(tr("请先连接 123 云盘并启用访达位置。"), systemImage: "info.circle")
                            .font(Workbench.note).foregroundStyle(Workbench.warning)
                    }
                } else {
                    ForEach(plans) { plan in card(plan) }
                }
                Text(tr("自动备份需要 MochiMount 保持运行。离线、节流或电量受限时延后执行。每个批次仅包含当次变化，可导出索引查找各文件的最近备份。"))
                    .font(Workbench.note).foregroundStyle(Workbench.stone).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: 820, alignment: .leading).padding(24).frame(maxWidth: .infinity)
        }
        .sheet(isPresented: $creating) { BackupEditor(workspace: workspace, plan: nil) }
        .sheet(item: $editing) { BackupEditor(workspace: workspace, plan: $0) }
        .alert(tr("移除这个备份计划？"), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { rule in
            Button(tr("取消"), role: .cancel) {}
            Button(tr("移除计划"), role: .destructive) { center.remove(rule, account: workspace.deliveryAccount) }
        } message: { rule in
            Text(tr("将清除“\(rule.sourceName)”在本机的计划和索引。原件和所有云端批次仍会保留。建议先导出索引。"))
        }
        .onChange(of: workspace.deliveryAccount) { _,_ in editing = nil; removing = nil; creating = false }
    }

    private func guide(_ icon: String, _ title: String, _ subtitle: String) -> some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: icon).font(.system(size: 18)).foregroundStyle(Workbench.accent)
                .frame(width: 34, height: 34).background(Workbench.sand.opacity(0.68), in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(Workbench.label)
                Text(subtitle).font(Workbench.note).foregroundStyle(Workbench.stone).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func card(_ plan: BackupRule) -> some View {
        let active = center.running == plan.id
        return VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 11) {
                FileGlyph(name: plan.sourceName, directory: true, side: 34)
                VStack(alignment: .leading, spacing: 4) {
                    Text(plan.sourceName).font(Workbench.section).lineLimit(1).truncationMode(.middle)
                    Text(plan.location).font(Workbench.note).lineLimit(1).truncationMode(.middle).help(plan.location)
                        .foregroundStyle(Workbench.stone)
                }
                Spacer(minLength: 6)
                if plan.schedule != .manual {
                    Toggle(tr("自动"), isOn: Binding(get: { plan.enabled }, set: { enabled in
                        var new = plan
                        new.enabled = enabled
                        do { try center.update(new, account: workspace.deliveryAccount) }
                        catch { center.notice = error.localizedDescription }
                    })).toggleStyle(.switch).disabled(active)
                }
                Menu {
                    Button(tr("编辑计划…")) { editing = plan }
                    Button(tr("导出备份索引…")) { center.export(plan) }.disabled(plan.lastAttempt == nil)
                    Divider()
                    Button(tr("移除计划…"), role: .destructive) { removing = plan }
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().disabled(active).accessibilityLabel(tr("计划操作"))
            }
            if let last = plan.latest {
                Divider()
                HStack {
                    Label(last.finished.formatted(date: .abbreviated, time: .shortened), systemImage: "checkmark.seal")
                        .foregroundStyle(Workbench.verified)
                    Spacer()
                    Text(tr("新增 \(last.uploaded)  ·  回读 \(last.verified)  ·  未变 \(last.unchanged)  ·  排除 \(last.ignored)"))
                }.font(Workbench.note).monospacedDigit()
                if let name = last.batch {
                    Text(tr("批次 \(name)  ·  \(WorkspaceFormat.bytes(last.bytes))")).font(Workbench.meta).foregroundStyle(Workbench.stone)
                }
            }
            if active {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(center.progress).font(Workbench.note).lineLimit(1).truncationMode(.middle).help(center.progress)
                    Spacer()
                    Button(tr("停止并暂停计划")) { center.stop() }.mochiSecondaryControl()
                }
            } else {
                if let error = plan.failure {
                    Label(error, systemImage: "exclamationmark.triangle").font(Workbench.note).foregroundStyle(Workbench.warning)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                let suspended = center.suspension(plan, workspace: workspace)
                HStack {
                    Label(plan.frequency, systemImage: "calendar").font(Workbench.note)
                    if let text = suspended ?? (network.deferBackground ? tr("自动任务已延后") : nil) {
                        Text(text).font(Workbench.note).foregroundStyle(Workbench.stone).lineLimit(1)
                    }
                    Spacer()
                    Button(tr("立即备份")) { center.run(plan, workspace: workspace) }.mochiSecondaryControl()
                        .disabled(center.busy || suspended != nil)
                }
            }
        }.padding(16).mochiPaper()
    }
}

/// A folded paper ticket in a stitched case, drawn in the app's native palette.
private struct BackupEmblem: View {
    let active: Bool
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 11).fill(Workbench.sand).frame(width: 54, height: 37).offset(y: 3)
            RoundedRectangle(cornerRadius: 6).fill(Workbench.inset)
                .overlay { RoundedRectangle(cornerRadius: 6).stroke(Workbench.border) }
                .frame(width: 38, height: 36).rotationEffect(.degrees(-10)).offset(y: -6)
            Image(systemName: active ? "arrow.up" : "checkmark").font(.system(size: 13, weight: .bold))
                .foregroundStyle(Workbench.verified).offset(y: -11)
            RoundedRectangle(cornerRadius: 8).fill(LinearGradient(colors: [Workbench.sand, Workbench.border],
                startPoint: .top, endPoint: .bottom)).frame(width: 56, height: 26).offset(y: 10)
                .overlay { RoundedRectangle(cornerRadius: 5).stroke(Workbench.accent.opacity(0.5),
                    style: StrokeStyle(lineWidth: 0.6, dash: [2, 2])).frame(width: 48, height: 18).offset(y: 10) }
            Image(systemName: "icloud.fill").foregroundStyle(Workbench.accent).offset(y: 10)
        }.frame(width: 60, height: 52).accessibilityHidden(true)
    }
}

@MainActor private struct BackupEditor: View {
    @ObservedObject var workspace: WorkspaceModel
    @Environment(\.dismiss) private var dismiss
    let plan: BackupRule?
    @ViewState private var source: URL?
    @ViewState private var destination: [String]?
    @ViewState private var rhythm = BackupRule.Rhythm.manual
    @ViewState private var hour = 22
    @ViewState private var unmetered = true
    @ViewState private var powered = false
    @ViewState private var exclusion = BackupRule.defaultExclusions
    @ViewState private var problem = ""
    @ViewState private var originalAccount: String?
    private let center = BackupCenter.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(plan == nil ? tr("新建备份计划") : tr("编辑备份计划")).font(Workbench.title)
            if let plan {
                VStack(alignment: .leading, spacing: 10) {
                    choose(tr("原件"), value: source?.path(percentEncoded: false) ?? plan.sourceName, prompt: tr("重新授权…")) {
                        if let src = try center.selectSource() { source = src }
                    }
                    Divider()
                    Text(plan.location).lineLimit(2).font(Workbench.note).foregroundStyle(Workbench.stone)
                }.padding(13).mochiPaper()
            } else {
                VStack(spacing: 11) {
                    choose(tr("本机"), value: source?.path(percentEncoded: false)) {
                        if let src = try center.selectSource() {
                            guard let root = workspace.deliveryRoot, BackupEngine.valid(source: src, provider: root) else {
                                throw CloudFailure(tr("请选择云盘目录之外的本机文件夹。"))
                            }
                            source = src
                        }
                    }
                    Divider()
                    choose(tr("云端"), value: destination.map { ([tr("123云盘")] + $0).joined(separator: " › ") }) {
                        if let path = try center.selectTarget(workspace) { destination = path }
                    }
                }.padding(13).mochiPaper()
            }
            HStack {
                Picker(tr("运行"), selection: $rhythm) {
                    ForEach(BackupRule.Rhythm.allCases, id: \.self) { Text(MochiLanguage.label($0.rawValue)).tag($0) }
                }.frame(width: 204)
                if rhythm == .daily {
                    Picker(tr("时间"), selection: $hour) {
                        ForEach(0..<24, id: \.self) { Text(String(format: "%02d:00", $0)).tag($0) }
                    }.frame(width: 140)
                }
                Spacer()
            }
            if rhythm == .changes || rhythm == .attached {
                Text(rhythm == .changes ? tr("每 5 分钟检查一次修改。") : tr("每次接入时检查。启动应用时，已连接的磁盘也会检查一次。"))
                    .font(Workbench.note).foregroundStyle(Workbench.stone)
            }
            Toggle(tr("仅使用非高成本网络"), isOn: $unmetered).toggleStyle(.checkbox)
            Toggle(tr("仅接通电源时执行"), isOn: $powered).toggleStyle(.checkbox)
            VStack(alignment: .leading, spacing: 6) {
                Text(tr("排除文件和文件夹")).font(Workbench.label)
                TextField(tr("示例  *.log, 缓存, 素材/草稿"), text: $exclusion).textFieldStyle(.roundedBorder)
                Text(tr("用逗号分隔，支持 *.log 和 .env.*。临时文件、.git 和 .svn 自动跳过。")).font(Workbench.meta).foregroundStyle(Workbench.stone)
            }
            if problem.isEmpty {
                Text(tr("备份包含未排除的隐藏文件。新增文件及缺少可靠版本信息的文件会完整回读，消耗下载流量。移除计划会保留云端备份。"))
                    .font(Workbench.note).foregroundStyle(Workbench.stone).fixedSize(horizontal: false, vertical: true)
            } else {
                Text(problem).font(Workbench.note).foregroundStyle(Workbench.warning).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(tr("取消")) { dismiss() }.keyboardShortcut(.cancelAction).mochiSecondaryControl()
                Button(tr("保存计划")) { save() }.keyboardShortcut(.defaultAction).buttonStyle(MochiButtonStyle())
                    .disabled(plan == nil && (source == nil || destination == nil))
            }
        }.frame(width: 442).padding(22).background(Workbench.background)
        .onAppear {
            originalAccount = workspace.deliveryAccount
            if let plan {
                rhythm = plan.schedule; hour = plan.hour
                unmetered = plan.unmetered; powered = plan.powered; exclusion = plan.exclude
            }
        }
    }

    private func choose(_ title: String, value: String?, prompt: String = tr("选择…"), action: @escaping () throws -> Void) -> some View {
        HStack {
            Text(title).font(Workbench.label)
            Text(value ?? tr("请选择文件夹")).lineLimit(1).truncationMode(.middle).help(value ?? "")
                .foregroundStyle(Workbench.stone).font(Workbench.note)
            Spacer()
            Button(prompt) {
                do { problem = ""; try action() } catch { problem = error.localizedDescription }
            }.mochiSecondaryControl()
        }
    }

    private func save() {
        do {
            guard let account = originalAccount, account == workspace.deliveryAccount else { throw DAVFileError.stale }
            var next = plan
            if let source {
                guard let root = workspace.deliveryRoot,
                      BackupEngine.valid(source: source, provider: root) else { throw DAVFileError.invalidPath }
                let active = source.startAccessingSecurityScopedResource()
                defer { if active { source.stopAccessingSecurityScopedResource() } }
                try plan?.verifyIdentity(source)
                let identity = try BackupRule.SourceID(source)
                let grant = try source.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                                    includingResourceValuesForKeys: nil, relativeTo: nil)
                if let destination, next == nil {
                    next = BackupRule(id: UUID(), account: account, sourceName: source.lastPathComponent, bookmark: grant, target: destination)
                }
                next?.identity = identity
                next?.bookmark = grant
            }
            guard var rule = next else { throw DAVFileError.invalidPath }
            rule.schedule = rhythm; rule.hour = hour; rule.unmetered = unmetered; rule.powered = powered; rule.exclude = exclusion
            try center.update(rule, account: account)
            dismiss()
        } catch { problem = error.localizedDescription }
    }
}
