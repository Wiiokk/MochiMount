import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class DeliveryDesk: NSObject, ObservableObject, NSWindowDelegate {
    private static var active: DeliveryDesk?
    private static var terminating = false
    private let workspace: WorkspaceModel
    private var window: NSWindow?
    private var account: String?
    private var observer: AnyCancellable?
    private var job: Task<Void, Never>?
    private var automatic: [UUID: Task<Void, Never>] = [:]
    private var reloadID = UUID()
    @Published private(set) var history: [DeliveryManifest] = []
    @Published var selection: UUID?
    @Published private(set) var busy = false
    @Published private(set) var progress = ""
    @Published private(set) var notice = ""
    private var publishing = false
    var current: DeliveryManifest? { history.first { $0.id == selection } }
    static var hasActiveDelivery: Bool { active?.publishing == true }
    static func stopForQuit() async {
        terminating = true
        active?.stopAll()
        await active?.job?.value
    }

    private init(workspace: WorkspaceModel) {
        self.workspace = workspace
        account = workspace.deliveryAccount
        super.init()
        observer = workspace.objectWillChange.debounce(for: .milliseconds(150), scheduler: RunLoop.main).sink { [weak self] in
            guard let self, self.workspace.deliveryAccount != self.account else { return }
            self.switchAccount()
        }
    }

    private func stopAll() {
        job?.cancel()
        automatic.values.forEach { $0.cancel() }
        automatic.removeAll()
    }
    private func switchAccount() {
        stopAll()
        account = workspace.deliveryAccount
        selection = nil
        history = []
        notice = ""
        reload()
        resume()
    }
    static func resumePending(_ workspace: WorkspaceModel) { controller(workspace).resume() }
    private func resume() {
        guard let account else { return }
        Task {
            guard let rows = try? await DeliveryArchive.shared.load(account),
                  self.account == account, !Self.terminating else { return }
            let cutoff = Date().addingTimeInterval(-7 * 86400)
            for report in rows where report.created >= cutoff && report.shouldRecheck {
                schedule(report)
            }
        }
    }
    private static func controller(_ workspace: WorkspaceModel) -> DeliveryDesk {
        if let active, active.workspace === workspace {
            if active.account != workspace.deliveryAccount { active.switchAccount() }
            return active
        }
        let desk = DeliveryDesk(workspace: workspace)
        active = desk
        return desk
    }
    static func show(workspace: WorkspaceModel, report: UUID? = nil) {
        let desk = controller(workspace)
        if desk.window == nil {
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 710, height: 545),
                                  styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            let content = NSHostingView(rootView: DeliveryDeskView(model: desk))
            // The initial empty state has a much smaller intrinsic size than the
            // populated audit. Do not let it collapse the scroll area on first open.
            content.sizingOptions = []
            window.contentView = content
            window.title = tr("整包核对")
            window.backgroundColor = NSColor(Workbench.background)
            window.minSize = .init(width: 580, height: 430)
            window.setContentSize(.init(width: 710, height: 545))
            window.isReleasedWhenClosed = false
            window.delegate = desk
            window.center()
            desk.window = window
        }
        if !desk.busy { desk.reload(select: report) }
        desk.window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
    func windowWillClose(_ notification: Notification) { window = nil }

    private func reload(select: UUID? = nil) {
        guard let account else { notice = tr("连接云盘后可查看本机为该账号保存的清单。"); return }
        let id = UUID()
        reloadID = id
        Task {
            do {
                let (saved, damaged) = try await DeliveryArchive.shared.history(account)
                guard self.account == account, id == reloadID else { return }
                if damaged > 0 { notice = tr("有 \(damaged) 份清单无法读取。已保留原文件，不影响其余清单核对。") }
                history = saved
                selection = saved.first(where: { $0.id == (select ?? selection) })?.id ?? saved.first?.id
            } catch {
                if self.account == account { notice = tr("无法读取清单。\(error.localizedDescription)") }
            }
        }
    }
    static func submitted(_ report: DeliveryManifest, workspace: WorkspaceModel) {
        guard !terminating, workspace.deliveryAccount == report.account else { return }
        let desk = controller(workspace)
        if desk.window != nil { desk.reload(select: report.id) }
        guard report.shouldRecheck else { return }
        desk.schedule(report)
    }
    private func schedule(_ report: DeliveryManifest) {
        if let existing = automatic[report.id], !existing.isCancelled { return }
        automatic[report.id] = Task {
            defer { if !Task.isCancelled || automatic[report.id]?.isCancelled == true { automatic[report.id] = nil } }
            // A new placeholder is not immediately visible to the remote DAV listing.
            // Limit automatic passes to metadata and let a manual check supersede them.
            for delay in [12, 45, 150] {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                while busy || NetworkPolicy.shared.deferBackground || (try? workspace.deliveryReadCredentials(account: report.account)) == nil {
                    guard !Task.isCancelled, !Self.terminating, account == report.account else { return }
                    do { try await Task.sleep(for: .seconds(35)) } catch { return }
                }
                guard !Task.isCancelled, !Self.terminating, account == report.account else { return }
                do {
                    let latest = try await DeliveryArchive.shared.get(account: report.account, id: report.id)
                    guard !Task.isCancelled, !busy, account == report.account else { continue }
                    guard latest.shouldRecheck else { return }
                    check(latest, deep: false, background: true)
                    await job?.value
                } catch { return }
            }
        }
    }
    func cancel() {
        if let id = selection { automatic[id]?.cancel() }
        job?.cancel()
    }
    private func begin(_ report: DeliveryManifest, background: Bool = false, publish: Bool = false,
                       operation: @escaping @MainActor () async throws -> Void) {
        guard !Self.terminating, !busy, workspace.deliveryAccount == report.account else { return }
        if !background { automatic[report.id]?.cancel() }
        busy = true
        publishing = publish
        notice = ""
        progress = tr("正在核对…")
        job = Task {
            defer { publishing = false; busy = false; job = nil; progress = "" }
            do { try await operation() }
            catch {
                guard account == report.account else { return }
                notice = error is CancellationError ? tr("已停止，保留上次核对结果。") : error.localizedDescription
            }
        }
    }
    private func credentials(for report: DeliveryManifest, background: Bool) throws -> DAVAccessCredentials {
        try Task.checkCancellation()
        if background && NetworkPolicy.shared.deferBackground { throw CancellationError() }
        return try workspace.deliveryReadCredentials(account: report.account)
    }
    private func audit(_ report: DeliveryManifest, deep: Bool, background: Bool) async throws -> DeliveryManifest {
        let c = try credentials(for: report, background: background)
        let result = try await report.audit(credentials: c, deep: deep, authorize: { [self] in
            _ = try await credentials(for: report, background: background)
        }, progress: { [self] done, total in
            await MainActor.run { self.progress = (deep ? tr("内容核验") : tr("目录核对")) + tr(" · \(done)/\(total)") }
        })
        _ = try credentials(for: report, background: background)
        try await DeliveryArchive.shared.save(result)
        if account == result.account {
            if let i = history.firstIndex(where: { $0.id == result.id }) { history[i] = result }
            else if window != nil { reload(select: result.id) }
        }
        return result
    }

    func check(_ report: DeliveryManifest, deep: Bool, background: Bool = false) {
        begin(report, background: background) { [self] in _ = try await audit(report, deep: deep, background: background) }
    }

    func repair(_ report: DeliveryManifest, parent: UUID) {
        guard let root = workspace.deliveryRoot, workspace.deliveryAccount == report.account, !busy,
              let top = report.items.first(where: { $0.parent == parent && $0.original.isEmpty }),
              let expected = top.stamp else { notice = tr("请先启用当前账号的访达位置。"); return }
        do { _ = try workspace.dropEndpoint(account: report.account) }
        catch { notice = error.localizedDescription; return }
        let panel = NSOpenPanel()
        panel.title = tr("补传缺项")
        panel.prompt = tr("核对并补传")
        panel.canChooseDirectories = expected.isDirectory
        panel.canChooseFiles = expected.isFile
        panel.canCreateDirectories = false
        panel.message = tr("请选择投递“\(top.name)”时使用的本机原件。只补传清单内仍然缺失且原件未变的项目，同名项目会保留。")
        guard panel.runModal() == .OK, let original = panel.url else { return }
        begin(report, publish: true) { [self] in
            let access = original.startAccessingSecurityScopedResource()
            defer { if access { original.stopAccessingSecurityScopedResource() } }
            guard let grant = DropDestinations().openGrant(in: root, account: report.account) else {
                throw CloudFailure(tr("没有访达位置的投递授权，请在菜单栏的“选择文件上传”中重新选择目录。"))
            }
            defer { grant.stopAccessingSecurityScopedResource() }
            let current = try await audit(report, deep: false, background: false)
            let eligible = Set(report.missingBranches(parent: parent).map(\.id))
            let missing = current.missingBranches(parent: parent).filter { eligible.contains($0.id) }
            guard !missing.isEmpty else { notice = tr("核对后没有可补传项。"); return }
            var submitted = Set<UUID>()
            var skipped = [String]()
            let c = try workspace.dropCredentials(account: report.account)
            for (index, branch) in missing.enumerated() {
                try Task.checkCancellation()
                progress = tr("正在补传 · \(index + 1)/\(missing.count)")
                do {
                    let components = report.target + branch.path
                    let destination = try DropDestinations.folder(Array(components.dropLast()), in: grant)
                    let remote = try components.reduce(c.endpoint) { try DAVFiles.safeChildURL(endpoint: c.endpoint, directory: $0, name: $1) }
                    let plan = try await current.repairPlan(branch, original: original, destination: destination, root: grant, endpoint: c.endpoint)
                    let validate: @MainActor () async throws -> Void = { [self] in
                        try await workspace.validateDropDomain(account: report.account, root: grant)
                        let rules = try await NativeProviderHost.protectedTrash(account: report.account, .init(action: .rules))
                        guard rules.globalWriteHold == nil else { throw CloudFailure(tr("已暂停写入，请在「最近删除」中复核。")) }
                        guard components.first != rules.reservedDirectory, !BrowserSafety.possibleVault(components),
                              try await DAVFiles.metadata(at: remote, credentials: c) == nil else { throw DAVFileError.exists }
                        try await workspace.validateDropDomain(account: report.account, root: grant)
                    }
                    try await validate()
                    _ = try await plan.deliver(plan.items[0], validate: validate)
                    submitted.insert(branch.id)
                } catch is CancellationError { throw CancellationError() }
                catch { skipped.append(branch.name + tr(" · ") + error.localizedDescription) }
            }
            guard account == report.account else { return }
            if !submitted.isEmpty {
                var next = current
                let roots = missing.filter { submitted.contains($0.id) }.map(\.path)
                for i in next.items.indices where next.items[i].parent == parent && roots.contains(where: { next.items[i].path.starts(with: $0) }) {
                    next.items[i].result = .waiting
                    next.items[i].unconfirmed = false
                }
                next.submitted = Date()
                try await DeliveryArchive.shared.save(next)
                reload(select: report.id)
                schedule(next)
            }
            notice = tr("已交给访达 \(submitted.count) 项 · 跳过 \(skipped.count) 项") + (skipped.first.map { tr("。首项原因 ") + $0 } ?? "")
        }
    }

    func export(_ report: DeliveryManifest) {
        guard workspace.deliveryAccount == report.account else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = tr("MochiMount-整包核对.json")
        panel.allowedContentTypes = [.json]
        panel.message = tr("包含投递的相对路径、大小、核对结果及可用的 SHA-256，请妥善保存。")
        guard panel.runModal() == .OK, let url = panel.url, workspace.deliveryAccount == report.account else { return }
        do { try report.exported().write(to: url, options: .atomic) }
        catch { notice = error.localizedDescription }
    }
    func remove(_ report: DeliveryManifest) {
        begin(report) { [self] in
            try await DeliveryArchive.shared.remove(report)
            reload()
        }
    }
}

private struct DeliveryDeskView: View {
    @ObservedObject var model: DeliveryDesk
    @ViewState private var reviewOnly = false
    @ViewState private var confirmingHash = false
    @ViewState private var confirmingClear = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Label(tr("整包核对"), systemImage: "checklist").font(Workbench.section)
                Spacer()
                if !model.history.isEmpty {
                    Picker(tr("投递记录"), selection: $model.selection) {
                        ForEach(model.history) { entry in
                            Text(entry.created.formatted(date: .abbreviated, time: .standard) + tr(" · ") + entry.title)
                                .lineLimit(1).tag(Optional(entry.id))
                        }
                    }.labelsHidden().frame(maxWidth: 340).disabled(model.busy)
                }
            }
            if let entry = model.current {
                summary(entry)
                items(entry)
                footer(entry)
            } else {
                ContentUnavailableView(tr("暂无投递清单"), systemImage: "checklist",
                    description: Text(tr("右键点击菜单栏图标，通过“选择文件上传”提交后，可在这里按清单核对。直接拖入访达的任务只显示在传输队列。")))
            }
            if !model.notice.isEmpty {
                Text(model.notice).font(Workbench.note).foregroundStyle(Workbench.warning)
                    .lineLimit(3).textSelection(.enabled).help(model.notice)
            }
        }
        .padding(20).background(Workbench.background)
    }

    private func summary(_ entry: DeliveryManifest) -> some View {
        let groups = entry.grouped
        let size = groups[.size, default: 0], proof = groups[.verified, default: 0]
        let target = ([tr("123云盘")] + entry.target).joined(separator: " › ")
        let total = entry.items.count - groups[.skipped, default: 0]
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(target).font(Workbench.label).lineLimit(1).truncationMode(.middle).help(target)
                Spacer()
                Text(entry.checked.map { tr("上次核对 ") + $0.formatted(date: .abbreviated, time: .shortened) } ?? tr("等待首次核对"))
                    .font(Workbench.meta).foregroundStyle(Workbench.stone)
            }
            let listed = total - entry.pending
            let count = entry.fileCount
            HStack(spacing: 20) {
                gauge(tr("目录核对通过"), listed, total, Workbench.accent)
                gauge(tr("本轮内容已验"), proof, count, Workbench.verified)
            }
            HStack(spacing: 14) {
                Text(tr("\(entry.pending) 项待核对")).foregroundStyle(entry.pending > 0 ? Workbench.warning : Workbench.verified)
                    .font(Workbench.label)
                Text(tr("目录 \(groups[.present, default: 0])"))
                Text(tr("大小一致 \(size)"))
                Text(tr("无指纹 \(entry.missingProofCount)"))
                Text(tr("跳过 \(groups[.skipped, default: 0])"))
            }.font(Workbench.note).monospacedDigit()
        }.padding(14).mochiPaper()
    }

    private func gauge(_ label: String, _ value: Int, _ total: Int, _ color: Color) -> some View {
        VStack(spacing: 5) {
            HStack {
                Text(label).foregroundStyle(Workbench.stone)
                Spacer()
                Text(total == 0 ? "—" : "\(value) / \(total)").monospacedDigit()
            }.font(Workbench.note)
            ProgressView(value: Double(value), total: Double(max(1, total))).tint(color).accessibilityLabel(label)
        }
    }

    private func items(_ entry: DeliveryManifest) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(tr("清单 · \(entry.items.count) 项")).font(Workbench.label)
                Spacer()
                Toggle(tr("仅看待核对"), isOn: $reviewOnly).toggleStyle(.checkbox).font(Workbench.note)
            }.padding(.horizontal, 14).padding(.vertical, 10)
            Divider()
            let rows = reviewOnly ? entry.items.filter { $0.result.needsReview } : entry.items
            if rows.isEmpty {
                Text(tr("当前筛选下没有项目")).foregroundStyle(Workbench.stone).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { item in
                            HStack(spacing: 10) {
                                Image(systemName: item.isFolder ? "folder" : "doc").frame(width: 16)
                                    .foregroundStyle(Workbench.stone)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.name).lineLimit(1).truncationMode(.middle).help(item.name).textSelection(.enabled)
                                    if !item.evidence.isEmpty {
                                        Text(item.evidence).font(Workbench.meta).lineLimit(1)
                                            .foregroundStyle(item.mismatch == true ? Workbench.warning : Workbench.stone)
                                    }
                                }
                                Spacer(minLength: 6)
                                if !item.isFolder, let stamp = item.stamp {
                                    Text(WorkspaceFormat.bytes(stamp.bytes)).font(Workbench.meta).foregroundStyle(Workbench.stone)
                                }
                                Text(item.result.label).font(Workbench.note)
                                    .foregroundStyle(item.result.needsReview ? Workbench.warning : (item.result == .verified ? Workbench.verified : Workbench.stone))
                                    .frame(width: 100, alignment: .trailing)
                            }.padding(.horizontal, 14).padding(.vertical, 8)
                            if item.id != rows.last?.id { Divider().padding(.horizontal, 14) }
                        }
                    }
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).mochiPaper()
    }

    private func footer(_ entry: DeliveryManifest) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(tr("目录核对检查名称、类型和大小。内容核验需有指纹，仅覆盖投递范围。"))
                .font(Workbench.note).foregroundStyle(Workbench.stone)
            if model.busy {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(model.progress).font(Workbench.note).monospacedDigit()
                    Spacer()
                    Button(tr("停止")) { model.cancel() }.mochiSecondaryControl()
                }
            } else {
                HStack(spacing: 8) {
                    Button(tr("导出…")) { model.export(entry) }.mochiSecondaryControl()
                    Button(tr("清除…")) { confirmingClear = true }.mochiSecondaryControl()
                    Spacer(minLength: 3)
                    repairMenu(entry)
                    if entry.hasContentProof {
                        Button(tr("核验内容…")) { confirmingHash = true }.mochiSecondaryControl()
                    }
                    Button(tr("核对目录")) { model.check(entry, deep: false) }.buttonStyle(MochiButtonStyle())
                }
                .alert(tr("下载云端文件核对内容？"), isPresented: $confirmingHash) {
                    Button(tr("取消"), role: .cancel) {}
                    Button(tr("开始核验")) { model.check(entry, deep: true) }
                } message: {
                    Text(tr("将依次下载有本机指纹的已投递文件并比对 SHA-256，预计最多读取 \(WorkspaceFormat.bytes(entry.totalBytes))。"))
                }
                .alert(tr("清除这份本机核对清单？"), isPresented: $confirmingClear) {
                    Button(tr("取消"), role: .cancel) {}
                    Button(tr("清除"), role: .destructive) { model.remove(entry) }
                } message: { Text(tr("会移除本机保存的相对路径和指纹，原件及云端文件保持不变。")) }
            }
        }
    }

    @ViewBuilder private func repairMenu(_ entry: DeliveryManifest) -> some View {
        let parents = Set(entry.items.filter { $0.result == .missing }.map(\.parent))
        let roots = entry.items.filter { $0.original.isEmpty && parents.contains($0.parent) }
        if !roots.isEmpty {
            Menu(tr("补传缺项")) {
                ForEach(roots) { root in
                    Button(root.name + "…") { model.repair(entry, parent: root.parent) }
                }
            }.fixedSize()
        }
    }
}
