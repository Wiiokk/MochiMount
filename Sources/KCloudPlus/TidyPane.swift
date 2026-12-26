import AppKit
import SwiftUI

@MainActor private final class TidyDesk: ObservableObject {
    @Published var selected = Set<String>()
    @Published var files = [TidyEntry]()
    @Published var history = [TidyChange]()
    @Published var preview = [TidyChange]()
    @Published var filter = TidyKind.all
    @Published var naming = TidyNaming()
    @Published var recursive = true
    @Published var mode = 0
    @Published var busy = false
    @Published var note = ""
    @Published var status = ""
    @Published var path = [String]()
    @Published var confirm = false
    @Published var undo = false
    private var running: Task<Void,Never>?
    private var connection: String?
    var visible: [TidyEntry] { files.filter { $0.match.contains(filter) } }
    func load(_ key: String?) {
        connection = key
        do { history = try key.map(TidyLog.load) ?? [] }
        catch { note = tr("无法读取历史。为避免覆盖原记录，暂停整理。") }
    }
    func cancel() { running?.cancel() }
    func scan(_ cloud: CloudModel, _ root: URL) {
        let panel = NSOpenPanel()
        panel.directoryURL = root; panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.prompt = tr("检查此目录"); panel.message = tr("只读取所选云盘目录的名称、大小和时间，不下载文件内容。")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let current = try DropDestinations.components(of:url,in:root)
            guard !BrowserSafety.possibleVault(current), !current.contains(where: { $0.hasPrefix(".kcloud-") }) else { throw FileCacheError.unsafe }
            let c = try cloud.accessCredentials()
            guard c.connectionID == connection else { throw DAVFileError.stale }
            files = []; selected.removeAll(); path = current; busy = true; filter = .all
            status = tr("正在读取目录…"); note = ""
            running = Task {
                defer { busy = false }
                do {
                    let (results, missing) = try await TidyEntry.scan(current,recursive:recursive,credentials:c)
                    try Task.checkCancellation()
                    guard connection == cloud.savedConnectionID else { throw DAVFileError.stale }
                    files = results
                    status = tr("\(results.count) 项") + (missing == 0 ? tr(" · 检查完成") : tr(" · 有未检查的项目或目录"))
                } catch { status = ""; note = Task.isCancelled ? tr("已停止检查") : error.localizedDescription }
            }
        } catch { note = error.localizedDescription }
    }
    private func grant(root: URL, key: String) throws -> URL {
        let destinations = DropDestinations()
        if let folder = destinations.openGrant(in:root,account:key) { return folder }
        let p = NSOpenPanel()
        p.directoryURL = root; p.canChooseDirectories = true; p.canChooseFiles = false; p.prompt = tr("允许整理")
        p.message = tr("选择「123云盘」根目录，仅移动稍后预览并确认的项目。")
        guard p.runModal() == .OK, let url = p.url else { throw CancellationError() }
        guard url.standardizedFileURL == root.standardizedFileURL || url.standardizedFileURL.path == root.standardizedFileURL.path,
              url.startAccessingSecurityScopedResource() else { throw FileCacheError.unsafe }
        do { try destinations.saveGrant(url,account:key) }
        catch { url.stopAccessingSecurityScopedResource(); throw error }
        return url
    }
    func review(_ cloud: CloudModel, undo row: TidyChange? = nil) {
        guard let root = cloud.finderRoot, let key = connection, key == cloud.savedConnectionID, !cloud.savedReadOnly else { return }
        do {
            let scope = try grant(root:root,key:key)
            defer { scope.stopAccessingSecurityScopedResource() }
            preview = []; undo = row != nil
            if let row { preview = [row]; confirm = true; return }
            var plans = [TidyChange]()
            var used = Set<String>()
            let chosen = visible.filter { selected.contains($0.id) && !$0.remote.isDirectory }
            for (i,item) in chosen.enumerated() {
                guard let name = naming.output(item.remote,ordinal:i+1) else { throw CloudFailure(tr("名称无效或无法读取修改时间。请调整命名规则。")) }
                let to = Array(item.path.dropLast()) + name
                try TidyChange.validate(item.path); try TidyChange.validate(to)
                if to == item.path { continue }
                let source = item.path.reduce(scope) { $0.appendingPathComponent($1) }
                let dest = to.reduce(scope) { $0.appendingPathComponent($1) }
                let stamp = try TidyStamp.read(source)
                guard item.remote.size == stamp.bytes, !FileManager.default.fileExists(atPath:dest.path),
                      used.insert(UploadPreflight.nameKey(to.joined(separator:"/"))).inserted else {
                    throw CloudFailure(tr("存在同名目标、版本不明或本机变化。请刷新目录或调整名称。"))
                }
                plans.append(.init(before:item.path,after:to,version:stamp))
            }
            guard !plans.isEmpty else { throw CloudFailure(tr("没有可应用的变化。请选择文件并修改命名规则。")) }
            preview = plans; confirm = true
        } catch is CancellationError {} catch { note = error.localizedDescription }
    }
    func apply(_ workspace: WorkspaceModel,_ cloud: CloudModel) {
        guard let key = connection, let root = cloud.finderRoot, !busy, !preview.isEmpty else { return }
        let batch = preview, reversing = undo
        confirm = false; busy = true; note = ""
        running = Task {
            defer { busy = false }
            var done = 0
            do {
                let scope = try grant(root:root,key:key)
                defer { scope.stopAccessingSecurityScopedResource() }
                var log = try TidyLog.load(key)
                let c = try workspace.dropCredentials(account:key)
                for change in batch {
                    try Task.checkCancellation()
                    status = tr("复核并提交 \(done+1) / \(batch.count)")
                    try await workspace.validateDropDomain(account:key,root:root)
                    let rules = try await NativeProviderHost.protectedTrash(account:key,.init(action:.rules))
                    let src = reversing ? change.after : change.before
                    let dst = reversing ? change.before : change.after
                    guard rules.globalWriteHold == nil, src.first != rules.reservedDirectory, dst.first != rules.reservedDirectory,
                          !cloud.savedReadOnly, workspace.unsettled.isEmpty else { throw CloudFailure(tr("请先完成传输并确认目录允许写入。")) }
                    let remote = try src.reduce(c.endpoint) { try DAVFiles.safeChildURL(endpoint:c.endpoint,directory:$0,name:$1) }
                    let target = try dst.reduce(c.endpoint) { try DAVFiles.safeChildURL(endpoint:c.endpoint,directory:$0,name:$1) }
                    let live = try await ProviderDAVWrites.require(remote,c)
                    guard live.size == change.version.bytes, !live.isDirectory,
                          try await DAVFiles.metadata(at:target,credentials:c) == nil else { throw DAVFileError.stale }
                    if !reversing {
                        guard let original = files.first(where: { $0.path == change.before }),
                              ProviderDAVWrites.sameVersion(original.remote,live) else { throw DAVFileError.stale }
                        log.insert(change,at:0)
                    }
                    guard let index = log.firstIndex(where: { $0.id == change.id }), !reversing || (!log[index].pending && log[index].undone == nil) else { throw DAVFileError.stale }
                    log[index].pending = true
                    try Task.checkCancellation()
                    _ = try workspace.dropCredentials(account:key)
                    try TidyLog.save(log,key)
                    do {
                        try change.perform(in:scope,undo:reversing)
                    } catch {
                        if reversing { log[index].pending = false }
                        else { log.remove(at:index) }
                        try TidyLog.save(log,key)
                        throw error
                    }
                    done += 1
                    log[index].pending = false
                    if reversing { log[index].undone = Date() }
                    try TidyLog.save(log,key)
                    history = log
                }
                status = tr("已交给访达 \(done) 项，请在传输队列核对同步状态。")
            } catch {
                status = tr("已提交 \(done) 项")
                note = Task.isCancelled ? tr("已停止，已提交的项目保留。") : tr("操作已停止。") + error.localizedDescription
            }
            if done > 0 { selected.removeAll(); files = []; mode = 1; workspace.refreshFinderActivity() }
        }
    }
}

@MainActor struct TidyPane: View {
    @ObservedObject var cloud: CloudModel
    @ObservedObject var workspace: WorkspaceModel
    @StateObject private var desk = TidyDesk()
    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            HStack {
                Picker(tr("视图"),selection:$desk.mode) {
                    Text(tr("整理助手")).tag(0);Text(tr("操作历史")).tag(1)
                }.labelsHidden().mochiAdaptivePicker()
                Spacer()
                if desk.busy {
                    ProgressView().controlSize(.small)
                    Button(tr("停止")) { desk.cancel() }.mochiSecondaryControl()
                } else if desk.mode == 0 {
                    Toggle(tr("含子目录"),isOn:$desk.recursive).toggleStyle(.checkbox).font(Workbench.note)
                    Button(tr("选择云盘目录…")) { if let root = cloud.finderRoot { desk.scan(cloud,root) } }.disabled(!cloud.nativeFinderEnabled)
                }
            }
            if !desk.note.isEmpty {
                Text(desk.note).font(Workbench.note).foregroundStyle(Workbench.warning).fixedSize(horizontal:false,vertical:true)
            }
            if !desk.status.isEmpty { Text(desk.status).font(Workbench.note).foregroundStyle(Workbench.stone) }
            if desk.mode == 1 { ledger }
            else if desk.files.isEmpty {
                Spacer()
                VStack(spacing:13) {
                    Image(systemName:"folder.badge.gearshape").font(.system(size:38,weight:.light)).foregroundStyle(Workbench.accent)
                    Text(tr("给文件夹理个顺序")).font(Workbench.title)
                    Text(cloud.nativeFinderEnabled ? tr("查找相似名称、大文件和空目录，预览批量更名或按月归档。") : tr("请先启用访达位置。"))
                        .font(Workbench.label).foregroundStyle(Workbench.stone)
                    Text(tr("每次最多检查 250 个目录、列出 1 万项。不会自动删除文件。")).font(Workbench.meta).foregroundStyle(Workbench.stone)
                }.frame(maxWidth:.infinity)
                Spacer()
            } else { results }
        }.padding(20).background(Workbench.background)
        .onAppear { desk.load(cloud.savedConnectionID) }
        .onDisappear { desk.cancel() }
        .sheet(isPresented:$desk.confirm) { confirmation }
    }
    private var ledger: some View {
        VStack(alignment:.leading,spacing:12) {
            Text(tr("整理操作按时间记录。撤销会检查原路径、文件身份和修改时间；若有变化将停止。"))
                .font(Workbench.note).foregroundStyle(Workbench.stone)
            List {
                Section(tr("更名与移动")) {
                    if desk.history.isEmpty { Text(tr("尚无整理操作")).foregroundStyle(.secondary) }
                    ForEach(desk.history) { row in
                        HStack {
                            VStack(alignment:.leading,spacing:3) {
                                Text(row.path).font(Workbench.label).lineLimit(1).truncationMode(.middle)
                                Text(row.date.formatted() + tr("  ·  原名 ") + row.undoTitle).font(Workbench.meta).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            if row.pending { Text(tr("请在访达核实")).foregroundStyle(Workbench.warning) }
                            else if row.undone != nil { Text(tr("已提交撤销")).foregroundStyle(.secondary) }
                            else { Button(tr("撤销…")) { desk.review(cloud,undo:row) }.mochiSecondaryControl()
                                    .disabled(desk.busy || cloud.savedReadOnly || !cloud.nativeFinderEnabled) }
                        }.padding(.vertical,4)
                    }
                }
                Section(tr("可追溯的传输")) {
                    ForEach(workspace.jobs.prefix(100)) { job in
                        Button {
                            workspace.requestedTransferID = job.id
                            cloud.pendingPage = "transfers"
                        } label: {
                            HStack {
                                FileGlyph(name:job.name,directory:job.isFolderTransfer,side:21)
                                Text(job.name).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(workspace.uploadStatus(for:job)?.title ?? job.stage)
                                Text(job.date.formatted()).foregroundStyle(.secondary)
                            }.font(Workbench.note).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }.listStyle(.inset).scrollContentBackground(.hidden).mochiPaper()
            Button(tr("查看最近删除与历史版本")) { cloud.pendingPage = "trash" }.mochiSecondaryControl()
        }
    }
    private var results: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Picker(tr("显示"),selection:$desk.filter) {
                    ForEach(TidyKind.allCases,id:\.self) { Text(MochiLanguage.label($0.rawValue)).tag($0) }
                }.frame(width:168).onChange(of:desk.filter) { _,_ in desk.selected.removeAll() }
                Spacer()
                Text(tr("\(desk.visible.count) 项 · 选中 \(desk.selected.count)")).font(Workbench.note)
                Button(tr("全选")) { desk.selected = Set(desk.visible.map(\.id)) }.mochiSecondaryControl()
            }
            if desk.filter == .duplicate { Text(tr("同大小只是候选。可在本机存储中对已有下载做内容查重。")).font(Workbench.note) }
            List(desk.visible,selection:$desk.selected) { row in
                HStack {
                    FileGlyph(name:row.remote.name,directory:row.remote.isDirectory,side:22)
                    Text(row.id).lineLimit(1).truncationMode(.middle).help(row.id)
                    Spacer()
                    Text(row.remote.size.map(WorkspaceFormat.bytes) ?? "—").font(Workbench.note.monospacedDigit()).foregroundStyle(Workbench.stone)
                    Button {
                        guard let root = cloud.finderRoot else { return }
                        NSWorkspace.shared.activateFileViewerSelecting([row.path.reduce(root){$0.appendingPathComponent($1)}])
                    } label: { Image(systemName:"arrow.up.right.square") }.buttonStyle(.plain).help(tr("在访达中定位"))
                }.tag(row.id)
            }.listStyle(.inset).scrollContentBackground(.hidden).mochiPaper()
            if desk.filter != .empty {
                HStack {
                    TextField(tr("前缀或新名称"),text:$desk.naming.prefix)
                    TextField(tr("查找"),text:$desk.naming.find)
                    TextField(tr("替换为"),text:$desk.naming.replace)
                    TextField(tr("后缀"),text:$desk.naming.suffix)
                }
                HStack {
                    Toggle(tr("替换主名"),isOn:$desk.naming.replaceStem)
                    Toggle(tr("加序号"),isOn:$desk.naming.sequence)
                    Toggle(tr("加日期"),isOn:$desk.naming.date)
                    Toggle(tr("小写扩展名"),isOn:$desk.naming.lower)
                }.toggleStyle(.checkbox).font(Workbench.note)
                HStack {
                    Toggle(tr("按修改年月分目录"),isOn:$desk.naming.group).toggleStyle(.checkbox)
                    Spacer()
                    Button(tr("预览整理…")) { desk.review(cloud) }
                        .disabled(desk.selected.isEmpty || desk.busy || cloud.savedReadOnly || !cloud.nativeFinderEnabled)
                }
            }
        }
    }
    private var confirmation: some View {
        VStack(alignment:.leading,spacing:14) {
            Text(desk.undo ? tr("确认撤销这次整理？") : tr("确认整理 \(desk.preview.count) 个文件？")).font(Workbench.title)
            Text(tr("仅提交到访达，不覆盖已有文件。操作可在历史中逐项尝试撤销。")).font(Workbench.note)
            List(desk.preview) { change in
                VStack(alignment:.leading,spacing:3) {
                    Text(desk.undo ? change.path : change.undoTitle).foregroundStyle(.secondary)
                    Label(desk.undo ? change.undoTitle : change.path,systemImage:"arrow.turn.down.right").font(Workbench.label)
                }.lineLimit(2)
            }
            HStack {
                Spacer()
                Button(tr("取消")) { desk.confirm = false }.keyboardShortcut(.cancelAction)
                Button(tr("确认提交")) { desk.apply(workspace,cloud) }.buttonStyle(MochiButtonStyle())
            }
        }.frame(width:500,height:360).padding(20)
    }
}
