import AppKit
import SwiftUI
import UserNotifications
import QuickLook

extension Notification.Name {
    static let finderTrashChanged = Self("MochiMountFinderTrashChanged")
}

@MainActor final class FinderTrashMenu: NSObject {
    let item = NSMenuItem(title: "撤销上一次删除", action: nil, keyEquivalent: "")
    private var latest: FinderTrashItem?
    private var account: String?
    private weak var cloud: CloudModel?
    private var loading: Task<Void, Never>?
    private var restoring = false

    override init() {
        super.init()
        item.target = self
        item.action = #selector(undo)
        item.isEnabled = false
    }

    func refresh(_ cloud: CloudModel) {
        loading?.cancel()
        self.cloud = cloud
        account = cloud.savedConnectionID
        latest = nil
        item.title = "撤销上一次删除"
        item.isEnabled = false
        guard !restoring, cloud.nativeFinderEnabled, !cloud.savedReadOnly, let account else { return }
        loading = Task {
            let state = try? await NativeProviderHost.protectedTrash(account: account, .init(action: .summary))
            guard !Task.isCancelled, account == cloud.savedConnectionID, cloud.nativeFinderEnabled, !cloud.savedReadOnly,
                  let recent = state?.latest, recent.managedElsewhere != true, let name = recent.path.last else { return }
            self.latest = recent
            item.title = "撤销删除“" + name + "”"
            item.isEnabled = true
        }
    }

    @objc private func undo() {
        guard !restoring, let id = latest?.id, let account, let cloud,
              account == cloud.savedConnectionID, cloud.nativeFinderEnabled, !cloud.savedReadOnly else { return }
        restoring = true
        item.isEnabled = false
        Task {
            defer { restoring = false }
            let alert = NSAlert()
            do {
                let result = try await NativeProviderHost.protectedTrash(account: account, .init(action: .restore, id: id))
                if UserDefaults.standard.bool(forKey: FinderTrashReminders.key) { FinderTrashReminders.update(result) }
                NotificationCenter.default.post(name: .finderTrashChanged, object: account)
                alert.messageText = "已恢复到原位置"
                alert.informativeText = latest?.path.joined(separator: "/") ?? ""
            } catch {
                alert.messageText = "未能确认恢复"
                alert.informativeText = error.localizedDescription
            }
            guard cloud.savedConnectionID == account else { return }
            NSApp.activate()
            alert.runModal()
        }
    }
}

@MainActor struct FinderTrashPane: View {
    @ObservedObject var model: CloudModel
    @ViewState private var state: FinderTrashSnapshot?
    @ViewState private var busy = false
    @ViewState private var message: String?
    @ViewState private var revision = 0

    @ViewState private var askVerify: FinderTrashFolder?
    @ViewState private var askDisable: FinderTrashFolder?
    @ViewState private var failed = false

    @AppStorage(FinderTrashReminders.key) private var reminders = false
    @ViewState private var editingFolder: FinderTrashFolder?
    @ViewState private var selectingJournal = false
    @ViewState private var importing = false
    var openVersions = false
    @ViewState private var versions = false
    @ViewState private var versionQuery = ""
    private struct ImportedRestore {
        let items: [FinderTrashItem]
        let account: String
        let choose: Bool
    }
    @ViewState private var importedRestore: ImportedRestore?
    @ViewState private var unlocking: FinderTrashItem?
    @ViewState private var selection = Set<UUID>()
    @ViewState private var operation: String?
    @ViewState private var verification: FinderTrashProgress?
    @ViewState private var stopAfterCurrent = false
    @ViewState private var previewFile: URL?
    @ViewState private var previewSnapshot: ConflictSnapshot?
    @ViewState private var fetching: Task<Void, Never>?

    private var readOnly: Bool { model.savedReadOnly || model.actualReadOnly == true }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let message {
                    Label(message, systemImage: failed ? "exclamationmark.triangle" : "checkmark.circle")
                        .font(Workbench.note).foregroundStyle(failed ? Workbench.warning : Workbench.verified)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                if model.nativeFinderEnabled {
                    if let operation { activity(operation) }
                    if let state {
                        VaultSafetyPanel(state: state, readOnly: readOnly, action: act).disabled(busy)
                        rules(state)
                        history(state)
                    } else if busy {
                        ProgressView("正在读取保护记录…").frame(maxWidth: .infinity).padding(.top, 60)
                    } else {
                        Button("重新读取") { revision += 1 }
                    }
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "externaldrive.badge.icloud").font(.system(size: 32)).foregroundStyle(Workbench.accent)
                        Text("启用访达位置后可管理删除保护").font(Workbench.section)
                        FinderEntryControl(model: model)
                    }.frame(maxWidth: .infinity).padding(.vertical, 60).mochiPaper()
                }
            }.frame(maxWidth: 820, alignment: .leading).padding(24).frame(maxWidth: .infinity)
        }
        .onAppear { if openVersions { versions = true } }
        .task(id: revision) {
            guard !busy, model.nativeFinderEnabled, let account = model.savedConnectionID else { return }
            await perform(.init(action: .list), account: account)
        }
        .quickLookPreview($previewFile)
        .onChange(of: previewFile) { _, url in if url == nil { previewSnapshot = nil } }
        .onDisappear { fetching?.cancel(); previewFile = nil; previewSnapshot = nil }
        .sheet(item: $editingFolder) { folder in
            HistoryRuleEditor(folder: folder) { policy in
                act(.init(action: .configureHistory, id: folder.id, history: policy))
            }
        }
        .sheet(isPresented: $selectingJournal) {
            JournalPasswordSheet(importing: importing) { password in
                Task { await journal(password: password, importing: importing) }
            }
        }
        .task(id: busy) {
            guard busy, let account = model.savedConnectionID else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                let update = try? await NativeProviderHost.protectedTrash(account: account, .init(action: .progress))
                guard !Task.isCancelled, account == model.savedConnectionID else { return }
                verification = update?.progress
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .finderTrashChanged)) { note in
            if note.object as? String == model.savedConnectionID { revision += 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // A protection rule is normally added in Finder while this panel is still open.
            if !busy && state != nil { revision += 1 }
        }
        .alert("恢复导入的云端副本？",
               isPresented: Binding(get: { importedRestore != nil }, set: { if !$0 { importedRestore = nil } }),
               presenting: importedRestore) { request in
            Button("取消", role: .cancel) {}
            Button("继续恢复") {
                if request.account == model.savedConnectionID {
                    recover(request.items, choose: request.choose, confirmed: true)
                }
            }
        } message: { request in
            let count = request.items.filter { $0.managedElsewhere == true }.count
            Text("所选项目含 \(count) 条导入记录。恢复会把共享的云端副本移出恢复区，原 Mac 也将无法再次恢复。若只需查看文件，请选择预览或下载副本。")
        }
        .alert("解除版本锁定？",
               isPresented: Binding(get: { unlocking != nil }, set: { if !$0 { unlocking = nil } }),
               presenting: unlocking) { row in
            Button("取消", role: .cancel) {}
            Button("解除锁定") { act(.init(action: .unlockVersion, id: row.id)) }
        } message: { row in
            Text("“" + (row.path.last ?? "") + "”将重新参与时间、数量和空间限制。请另存需要永久保留的内容。")
        }
        .alert("为重要文件夹开启增强校验？",
               isPresented: Binding(get: { askVerify != nil }, set: { if !$0 { askVerify = nil } }),
               presenting: askVerify) { folder in
            Button("取消", role: .cancel) {}
            Button("开启增强校验") { act(.init(action: .enableVerification, id: folder.id)) }
        } message: { folder in
            Text("今后在这台 Mac 的“\(folder.path.last ?? "")”及其子目录上传文件时，将完整下载新版并核对 SHA-256。每上传 1 GB 至少额外下载 1 GB，覆盖文件还会读取旧版。校验失败时保留旧版备份。")
        }
        .alert("关闭这个文件夹的保护？",
               isPresented: Binding(get: { askDisable != nil }, set: { if !$0 { askDisable = nil } }),
               presenting: askDisable) { folder in
            Button("取消", role: .cancel) {}
            Button("关闭保护", role: .destructive) { act(.init(action: .unprotect, id: folder.id)) }
        } message: { folder in
            Text("将移除“\(folder.path.last ?? "")”的删除保护、版本历史与增强校验规则。其他文件夹的规则继续生效。已有删除记录保留至各自到期日。")
        }
    }

    private func rules(_ state: FinderTrashSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: state.folders.isEmpty ? "shield" : "checkmark.shield.fill")
                    .font(.system(size: 19, weight: .medium)).foregroundStyle(Workbench.accent)
                    .frame(width: 36, height: 36)
                    .background(Workbench.sand, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .accessibilityHidden(true)
                Text(state.folders.isEmpty ? "尚未保护任何文件夹" : "已保护 \(state.folders.count) 个文件夹")
                    .font(Workbench.title).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                if busy { ProgressView().controlSize(.small) }
                Menu {
                    Button("导出加密记录…") { importing = false; selectingJournal = true }
                    Button("导入恢复记录…") { importing = true; selectingJournal = true }.disabled(readOnly)
                    Divider()
                    Toggle("到期前一天提醒", isOn: Binding(get: { reminders }, set: { setReminders($0) }))
                } label: { Label("更多", systemImage: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).fixedSize().disabled(busy)
                Button { revision += 1 } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 16, height: 20)
                }.mochiSecondaryControl().disabled(busy).help("刷新记录").accessibilityLabel("刷新记录")
            }
            Text("在访达的“123云盘”中右键点按文件夹，选择“开启删除保护（7 天）”。")
                .font(Workbench.note).foregroundStyle(Workbench.stone).lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
            if readOnly {
                Label("当前连接只读，暂时无法修改保护规则或恢复项目。", systemImage: "lock")
                    .font(Workbench.note).foregroundStyle(Workbench.stone)
            } else if state.folders.isEmpty {
                Button { model.openVolume() } label: { Label("去访达选择文件夹", systemImage: "folder.badge.plus") }
            }
            if !state.folders.isEmpty {
                ForEach(state.folders) { folder in
                    Divider()
                    ruleRow(folder, inherited: state.folders.contains {
                        $0.id != folder.id && $0.enhancedVerification == true && folder.path.starts(with: $0.path)
                    })
                }
                Text("增强校验会额外回读新上传的文件。删除保护和恢复通常各需回读两次。删除记录每次可延期 7 天，最长保留 91 天。")
                    .font(Workbench.note).foregroundStyle(Workbench.stone)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.padding(20).frame(maxWidth: .infinity, alignment: .leading).mochiPaper()
    }

    private func ruleRow(_ folder: FinderTrashFolder, inherited: Bool) -> some View {
        HStack(spacing: 12) {
            FileGlyph(name: folder.path.last ?? "", directory: true, side: 28)
            VStack(alignment: .leading, spacing: 4) {
                Text(folder.path.last ?? "").font(Workbench.label)
                Text(parentPath(folder.path)).font(Workbench.meta).foregroundStyle(Workbench.stone)
            }.lineLimit(1).truncationMode(.middle).help(folder.path.joined(separator: "/"))
            Spacer(minLength: 4)
            if inherited && folder.enhancedVerification != true {
                Label("上级已启用校验", systemImage: "checkmark.shield").font(Workbench.note).foregroundStyle(Workbench.verified)
            } else {
                Toggle("增强校验", isOn: Binding(get: { folder.enhancedVerification == true }, set: { enabled in
                    if enabled { askVerify = folder }
                    else { act(.init(action: .disableVerification, id: folder.id)) }
                })).toggleStyle(.switch).font(Workbench.note).disabled(busy || readOnly)
                    .accessibilityLabel("为\(folder.path.last ?? "文件夹")启用增强校验")
            }
            Button(folder.history.map { "保留 \($0.count) 版" } ?? "历史版本…") { editingFolder = folder }
                .mochiSecondaryControl().controlSize(.small).disabled(busy || readOnly)
            Menu {
                Button("关闭保护…", role: .destructive) { askDisable = folder }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).fixedSize().disabled(busy || readOnly)
            .accessibilityLabel("管理文件夹保护")
        }.padding(.vertical, 2)
    }

    private func activity(_ title: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                ProgressView().controlSize(.small)
                Text(title).font(Workbench.label)
                Spacer()
                if operation?.hasPrefix("正在恢复") == true {
                    Button(stopAfterCurrent ? "即将停止" : "当前项后停止") { stopAfterCurrent = true }
                        .mochiSecondaryControl().disabled(stopAfterCurrent)
                }
            }
            if let progress = verification {
                Text("正在核对 · " + progress.name).font(Workbench.note).lineLimit(1).truncationMode(.middle)
                if let total = progress.total, total > 0 {
                    ProgressView(value: min(Double(progress.read) / Double(total), 1)).tint(Workbench.verified)
                }
                Text("已回读 " + WorkspaceFormat.bytes(progress.read)).font(Workbench.meta.monospacedDigit())
                    .foregroundStyle(Workbench.stone)
            }
        }.padding(16).mochiPaper()
    }

    private func history(_ state: FinderTrashSnapshot) -> some View {
        let query = versions ? versionQuery.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let all = state.items.filter { ($0.isVersion == true) == versions }
        let rows = query.isEmpty ? all : all.filter { $0.path.joined(separator: "/").localizedStandardContains(query) }
        let eligible = rows.filter { $0.ready && $0.expires > Date() && $0.lockedVersion != true }
        let chosen = eligible.filter { selection.contains($0.id) }
        let used = rows.compactMap(\.bytes).filter { $0 > 0 }.reduce(Int64(0)) { a, b in a > Int64.max - b ? Int64.max : a + b }
        let partial = rows.contains { $0.bytes == nil }
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Picker("记录", selection: $versions) {
                    Text("最近删除").tag(false)
                    Text("历史版本").tag(true)
                }.pickerStyle(.segmented).labelsHidden().fixedSize().disabled(busy)
                    .onChange(of: versions) { _, _ in selection.removeAll() }
                Spacer(minLength: 0)
                if !rows.isEmpty {
                    Text("\(eligible.count) 项可恢复 · " + (partial ? "至少 " : "云端占用 ") + WorkspaceFormat.bytes(used))
                        .font(Workbench.note.monospacedDigit()).foregroundStyle(Workbench.stone)
                }
            }
            if versions && !all.isEmpty {
                TextField("按文件名或原始路径筛选历史版本", text: $versionQuery)
                    .textFieldStyle(.roundedBorder).controlSize(.large).disabled(busy)
                    .onChange(of: versionQuery) { _, _ in selection.removeAll() }
            }
            if rows.isEmpty && !query.isEmpty {
                Text("没有符合条件的历史版本").font(Workbench.note).foregroundStyle(Workbench.stone)
                    .frame(maxWidth: .infinity).padding(.vertical, 18)
            } else if rows.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: versions ? "clock.arrow.circlepath" : "tray")
                        .font(.system(size: 26)).foregroundStyle(Workbench.accent)
                    Text(versions ? "尚无历史版本" : "暂无待恢复的项目").font(Workbench.label)
                    Text(versions ? "在上方为重要文件夹开启历史版本，可将被覆盖的旧文件另存为副本。" :
                        "仅保护这台 Mac 通过访达删除的项目。恢复副本占用云端空间，7 天后可自动清理。")
                        .font(Workbench.note).foregroundStyle(Workbench.stone)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                }.frame(maxWidth: .infinity).padding(.horizontal, 20).padding(.vertical, 32).mochiPaper()
            } else {
                selectionBar(eligible, chosen)
                if versions {
                    Text("选择同一文件的两个版本可对比。恢复时将旧版移出历史并另存为副本，当前文件不变。锁定版本不自动清理，解锁后可恢复。")
                        .font(Workbench.note).foregroundStyle(Workbench.stone).fixedSize(horizontal: false, vertical: true)
                    let selected = rows.filter { selection.contains($0.id) }
                    if selected.count == 2 && selected[0].path == selected[1].path {
                        ArchiveVersionComparison(first: selected[0], second: selected[1])
                    }
                    versionTimeline(rows)
                } else {
                    LazyVStack(spacing: 10) {
                        ForEach(rows) { entry in entryRow(entry) }
                    }
                }
            }
        }
    }

    private func versionTimeline(_ rows: [FinderTrashItem]) -> some View {
        let groups = Dictionary(grouping: rows, by: \.path)
        let names = groups.keys.sorted {
            (groups[$0]?.first?.deleted ?? .distantPast) > (groups[$1]?.first?.deleted ?? .distantPast)
        }
        return LazyVStack(alignment: .leading, spacing: 14) {
            ForEach(names, id: \.self) { path in
                let versions = groups[path] ?? []
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        FileGlyph(name: path.last ?? "", directory: false, side: 30)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(path.last ?? "").font(Workbench.label).lineLimit(1).truncationMode(.middle)
                            Text(parentPath(path)).font(Workbench.note).foregroundStyle(Workbench.stone)
                                .lineLimit(1).truncationMode(.middle)
                        }.help(path.joined(separator: "/"))
                        Spacer()
                        Text("\(versions.count) 版").font(Workbench.meta.monospacedDigit()).foregroundStyle(Workbench.stone)
                    }
                    Divider()
                    ForEach(Array(versions.enumerated()), id: \.element.id) { index, item in
                        versionItem(item, older: index + 1 < versions.count ? versions[index + 1] : nil)
                    }
                }.padding(16).mochiPaper()
            }
        }
    }

    private func versionItem(_ item: FinderTrashItem, older: FinderTrashItem?) -> some View {
        let locked = item.lockedVersion == true
        let ready = item.ready && item.expires > Date()
        return HStack(spacing: 10) {
            ZStack {
                Rectangle().fill(Workbench.border).frame(width: 1).padding(.vertical, -7)
                Circle().fill(Workbench.inset).frame(width: 12, height: 12)
                Circle().fill(locked ? Workbench.accent : Workbench.verified).frame(width: 7, height: 7)
            }.frame(width: 14).accessibilityHidden(true)
            Toggle("选择版本", isOn: Binding(get: { selection.contains(item.id) }, set: { value in
                if value { selection.insert(item.id) } else { selection.remove(item.id) }
            })).toggleStyle(.checkbox).labelsHidden().disabled(!ready || busy).accessibilityLabel("选择 " + item.deleted.formatted())
            VStack(alignment: .leading, spacing: 4) {
                Text(item.deleted.formatted(date: .abbreviated, time: .shortened))
                    .font(Workbench.label.monospacedDigit()).lineLimit(1)
                HStack(spacing: 7) {
                    if let bytes = item.bytes { Text(WorkspaceFormat.bytes(bytes)) }
                    if let older { Text(ArchiveVersionComparison.difference(older, item)) }
                }.lineLimit(1).font(Workbench.meta.monospacedDigit()).foregroundStyle(Workbench.stone)
                if let detail = item.detail {
                    Text(detail).font(Workbench.note).foregroundStyle(Workbench.warning).fixedSize(horizontal: false, vertical: true)
                } else {
                    let until = locked ? "锁定保留" : (item.expires.formatted(date: .numeric, time: .omitted) + " 到期")
                    Text((item.managedElsewhere == true ? "导入 · " : "") + until)
                        .font(Workbench.meta).foregroundStyle(locked ? Workbench.accent : Workbench.stone)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if ready {
                if item.managedElsewhere != true {
                    Button {
                        if locked { unlocking = item }
                        else { act(.init(action: .lockVersion, id: item.id)) }
                    } label: {
                        Image(systemName: locked ? "lock.fill" : "lock.open")
                            .foregroundStyle(locked ? Workbench.accent : Workbench.stone).frame(width: 24, height: 26)
                    }.buttonStyle(.plain).disabled(busy || readOnly)
                        .help(locked ? "解除版本锁定" : "锁定保留，不自动清理")
                        .accessibilityLabel(locked ? "解除版本锁定" : "锁定版本")
                }
                Button("预览") { readCopy(item, save: false) }.mochiSecondaryControl().disabled(busy)
                Menu {
                    Button("下载副本…") { readCopy(item, save: true) }
                    Divider()
                    Button("恢复为副本") { recover([item]) }.disabled(readOnly || locked)
                    Button("另选恢复目录…") { recover([item], choose: true) }.disabled(readOnly || locked)
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).fixedSize().disabled(busy).accessibilityLabel("更多版本操作")
            }
        }.padding(.vertical, 3)
    }

    private func selectionBar(_ items: [FinderTrashItem], _ chosen: [FinderTrashItem]) -> some View {
        HStack(spacing: 10) {
            Button(chosen.count == items.count && !chosen.isEmpty ? "取消全选" : "全选") {
                selection = chosen.count == items.count ? [] : Set(items.map(\.id))
            }.mochiSecondaryControl().disabled(items.isEmpty)
            Text("已选 \(selection.count) 项").font(Workbench.note).foregroundStyle(Workbench.stone)
            if versions && selection.count > chosen.count {
                Text("包含锁定版本，无法批量恢复").font(Workbench.note).foregroundStyle(Workbench.stone)
                    .lineLimit(1).help("解除锁定或取消勾选已锁定版本后，可批量恢复。")
            } else if !chosen.isEmpty {
                Text(estimatedTraffic(chosen)).font(Workbench.note.monospacedDigit()).foregroundStyle(Workbench.stone)
                    .lineLimit(1).help("按恢复前后各一次完整回读估算。")
            }
            Spacer(minLength: 0)
            Menu {
                Button("恢复到原目录，自动避让同名") { recover(chosen) }
                Button("另选恢复目录…") { recover(chosen, choose: true) }
                if !versions {
                    Divider()
                    Button("延长 7 天") { recover(chosen, extend: true) }
                        .disabled(!chosen.allSatisfy { $0.canExtend == true })
                }
            } label: { Text("批量处理") }
                .disabled(chosen.isEmpty || chosen.count != selection.count).fixedSize()
        }.disabled(busy || readOnly)
    }

    private func estimatedTraffic(_ rows: [FinderTrashItem]) -> String {
        var total: Int64 = 0
        for row in rows {
            guard let size = row.bytes, size >= 0, size <= (Int64.max - total) / 2 else { return "恢复流量未知" }
            total += size * 2
        }
        return "恢复预计回读 " + WorkspaceFormat.bytes(total)
    }

    private func entryRow(_ entry: FinderTrashItem) -> some View {
        let ready = entry.ready && entry.expires > Date()
        return HStack(spacing: 12) {
            Toggle("选择", isOn: Binding(get: { selection.contains(entry.id) }, set: { value in
                if value { selection.insert(entry.id) } else { selection.remove(entry.id) }
            })).toggleStyle(.checkbox).labelsHidden().disabled(!ready || busy || readOnly)
                .accessibilityLabel("选择 " + (entry.path.last ?? ""))
            FileGlyph(name: entry.path.last ?? "", directory: entry.directory, side: 30)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    Text(entry.path.last ?? "").font(Workbench.label).lineLimit(1).truncationMode(.middle)
                    if let bytes = entry.bytes {
                        Text(WorkspaceFormat.bytes(bytes)).font(Workbench.meta.monospacedDigit()).foregroundStyle(Workbench.stone)
                            .fixedSize()
                    }
                }
                Text(parentPath(entry.path)).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    .font(Workbench.note).foregroundStyle(Workbench.stone)
                Text((entry.managedElsewhere == true ? "导入 · 删除 " : "删除 ") + entry.deleted.formatted(date: .numeric, time: .shortened)
                     + " · 到期 " + entry.expires.formatted(date: .numeric, time: .shortened))
                    .font(Workbench.meta.monospacedDigit())
                    .foregroundStyle(entry.expires.timeIntervalSinceNow < 86400 ? Workbench.warning : Workbench.stone)
                if let detail = entry.detail {
                    Text(detail).font(Workbench.note).foregroundStyle(Workbench.warning)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if ready {
                Button(versions ? "恢复为副本" : "恢复") { recover([entry]) }
                    .mochiSecondaryControl().disabled(busy || readOnly).help(estimatedTraffic([entry]))
                Menu {
                    if !entry.directory {
                        Button("快速查看…") { readCopy(entry, save: false) }
                        Button("另存副本…") { readCopy(entry, save: true) }
                        Divider()
                    }
                    Button("另选恢复目录…") { recover([entry], choose: true) }.disabled(readOnly)
                    if !versions {
                        Button("延长 7 天") { recover([entry], extend: true) }.disabled(readOnly || entry.canExtend != true)
                    }
                } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton)
                    .fixedSize().disabled(busy).accessibilityLabel("更多恢复选项")
            }
        }.padding(16).mochiPaper()
    }

    private func parentPath(_ components: [String]) -> String {
        "123云盘" + components.dropLast().map { "/" + $0 }.joined()
    }

    private func setReminders(_ enabled: Bool) {
        if !enabled {
            reminders = false
            FinderTrashReminders.update(nil)
            return
        }
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        Task {
            let granted = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
            reminders = granted == true
            if granted == true { FinderTrashReminders.update(state) }
            else { failed = true; message = "请在系统设置中允许 MochiMount 发送通知。" }
        }
    }

    private func act(_ request: FinderTrashRequest) {
        guard !busy, let account = model.savedConnectionID else { return }
        Task { await perform(request, account: account) }
    }

    private func readCopy(_ item: FinderTrashItem, save: Bool) {
        guard !busy, !item.directory, let account = model.savedConnectionID else { return }
        var target: URL?
        if save {
            let panel = NSSavePanel()
            panel.title = "另存恢复副本"
            let name = (item.path.last ?? "恢复") as NSString
            let suffix = name.pathExtension
            panel.nameFieldStringValue = name.deletingPathExtension + "（副本）" + (suffix.isEmpty ? "" : "." + suffix)
            guard panel.runModal() == .OK, let url = panel.url else { return }
            guard !FileManager.default.fileExists(atPath: url.path) else {
                failed = true; message = "已有同名文件，请使用新名称。"; return
            }
            target = url
        }
        busy = true
        message = nil
        operation = "正在下载并核对副本…"
        fetching = Task {
            defer { busy = false; operation = nil; verification = nil; fetching = nil }
            do {
                let credentials = try model.accessCredentials()
                let request = FinderTrashRequest(action: .preview, id: item.id)
                let source = try await NativeProviderHost.protectedTrash(account: account, request)
                guard credentials.connectionID == account, let url = source.previewURL, let hash = source.previewDigest,
                      let file = try await DAVFiles.metadata(at: url, credentials: credentials), !file.isDirectory else {
                    throw FileCacheError.remoteChanged
                }
                let copy = try await ConflictSnapshot.read(file, using: credentials)
                guard try await ManagedUpload.fingerprint(copy.file).sha256 == hash else { throw FileCacheError.remoteChanged }
                let after = try await NativeProviderHost.protectedTrash(account: account, request)
                try Task.checkCancellation()
                guard after.previewURL == url, after.previewDigest == hash, model.savedConnectionID == account else {
                    throw FileCacheError.remoteChanged
                }
                if let target {
                    try await copy.saveNewFile(at: target) {
                        try await MainActor.run {
                            guard model.savedConnectionID == account else { throw FileCacheError.remoteChanged }
                        }
                    }
                    message = "已另存“" + target.lastPathComponent + "”，云端记录保留。"
                } else {
                    previewSnapshot = copy
                    previewFile = copy.file
                }
                failed = false
            } catch {
                if !Task.isCancelled { failed = true; message = error.localizedDescription }
            }
        }
    }

    private func chooseParent(_ account: String) async throws -> [String]? {
        guard let root = try await NativeProviderHost.state(account: account).root else {
            throw CloudFailure("请先启用访达位置。")
        }
        let panel = NSOpenPanel()
        panel.directoryURL = root
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "在当前「123云盘」访达位置中选择一个恢复目录。"
        guard panel.runModal() == .OK, let chosen = panel.url else { return nil }
        let prefix = root.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let parts = chosen.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard parts.starts(with: prefix) else { throw CloudFailure("请选择当前云盘内的文件夹。") }
        return Array(parts.dropFirst(prefix.count))
    }

    private func recover(_ rows: [FinderTrashItem], choose: Bool = false, extend: Bool = false, confirmed: Bool = false) {
        guard !busy, !readOnly, !rows.isEmpty, let account = model.savedConnectionID else { return }
        if !confirmed, !extend, rows.contains(where: { $0.managedElsewhere == true }) {
            importedRestore = ImportedRestore(items: rows, account: account, choose: choose)
            return
        }
        busy = true
        stopAfterCurrent = false
        message = nil
        Task {
            defer { busy = false; operation = nil; verification = nil }
            do {
                var parent: [String]?
                if choose {
                    guard let picked = try await chooseParent(account) else { return }
                    parent = picked
                }
                var errors: [String] = []
                var completed = 0
                var resultPath: [String]?
                for row in rows {
                    guard !stopAfterCurrent, !Task.isCancelled, !readOnly, model.savedConnectionID == account else { break }
                    operation = (extend ? "正在延期 " : "正在恢复 ") + "\(completed + errors.count + 1) / \(rows.count)"
                    let request = FinderTrashRequest(action: extend ? .extend : .restore, id: row.id, parent: parent, rename: true)
                    do {
                        let result = try await NativeProviderHost.protectedTrash(account: account, request)
                        guard account == model.savedConnectionID else { return }
                        state = result
                        resultPath = result.restoredPath
                        selection.remove(row.id)
                        completed += 1
                    } catch { errors.append((row.path.last ?? "") + " · " + error.localizedDescription) }
                }
                if reminders { FinderTrashReminders.update(state) }
                failed = !errors.isEmpty
                let summary = (extend ? "已延长 7 天" : "已恢复") + " · \(completed)/\(rows.count) 项"
                if let path = resultPath, rows.count == 1 { message = "已恢复到 123云盘/" + path.joined(separator: "/") }
                else { message = summary + (errors.isEmpty ? "" : "\n" + errors.prefix(4).joined(separator: "\n")) }
            } catch { failed = true; message = error.localizedDescription }
        }
    }

    private func journal(password: String, importing: Bool) async {
        guard !busy, let account = model.savedConnectionID else { return }
        busy = true
        message = nil
        defer { busy = false; operation = nil; verification = nil }
        do {
            if importing {
                let panel = NSOpenPanel()
                panel.allowsMultipleSelection = false
                guard panel.runModal() == .OK, let source = panel.url else { return }
                guard let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= ProtectedJournalPackage.maximum else {
                    throw CloudFailure("恢复记录文件过大。")
                }
                operation = "正在核对恢复记录…"
                let bytes = try Data(contentsOf: source)
                let data = try await Task.detached { try ProtectedJournalPackage.open(bytes, password: password) }.value
                guard account == model.savedConnectionID, !readOnly else { throw CloudFailure("当前连接不能导入记录。") }
                let request = FinderTrashRequest(action: .importJournal, journal: data)
                let updated = try await NativeProviderHost.protectedTrash(account: account, request)
                guard account == model.savedConnectionID else { return }
                state = updated
                if reminders { FinderTrashReminders.update(updated) }
                message = "已合并有效记录，保留了当前保护规则。"
            } else {
                let panel = NSSavePanel()
                panel.nameFieldStringValue = "MochiMount-恢复记录.mochi"
                guard panel.runModal() == .OK, let target = panel.url else { return }
                operation = "正在加密恢复记录…"
                guard let data = try await NativeProviderHost.protectedTrash(account: account, .init(action: .exportJournal)).journal else {
                    throw CloudFailure("未读取到可导出的恢复记录。")
                }
                let box = try await Task.detached { try ProtectedJournalPackage.seal(data, password: password) }.value
                guard account == model.savedConnectionID else { return }
                try box.write(to: target, options: .atomic)
                message = "已导出加密记录。请妥善保存恢复口令。"
            }
            failed = false
        } catch { failed = true; message = error.localizedDescription }
    }

    private func perform(_ request: FinderTrashRequest, account: String) async {
        guard !busy else { return }
        busy = true
        message = nil
        defer { busy = false; verification = nil; operation = nil }
        do {
            let result = try await NativeProviderHost.protectedTrash(account: account, request)
            guard account == model.savedConnectionID, !Task.isCancelled else { return }
            state = result
            selection.formIntersection(Set(result.items.filter(\.ready).map(\.id)))
            failed = false
            switch request.action {
            case .lockVersion: message = "版本已锁定，仍占用云端空间。"
            case .unlockVersion: message = "已解除版本锁定。"
            case .pauseWrites: message = "新的访达写入已暂停。"
            case .resumeWrites: message = request.allowOnce == true ? "访达写入已恢复，可在一分钟内重试刚才的操作一次。" : "访达写入已恢复。"
            case .enableVerification: message = "已开启增强校验，后续上传将回读云端文件。"
            case .disableVerification: message = "已移除这条增强校验规则，删除保护仍然生效。"
            case .unprotect: message = "已关闭这条保护规则。"
            case .configureHistory: message = request.history == nil ? "已关闭此文件夹的版本历史。" : "已保存历史版本设置。"
            default: break
            }
        } catch {
            guard account == model.savedConnectionID, !Task.isCancelled else { return }
            failed = true
            message = error.localizedDescription
        }
    }
}
