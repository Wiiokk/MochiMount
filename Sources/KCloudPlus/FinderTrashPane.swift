import AppKit
import SwiftUI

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
            let state = try? await NativeProviderHost.protectedTrash(account: account, .init(action: .list))
            guard !Task.isCancelled, account == cloud.savedConnectionID, cloud.nativeFinderEnabled, !cloud.savedReadOnly,
                  let recent = state?.latest, let name = recent.path.last else { return }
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
                _ = try await NativeProviderHost.protectedTrash(account: account, .init(action: .restore, id: id))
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
                    if let state {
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
        .task(id: revision) {
            guard !busy, model.nativeFinderEnabled, let account = model.savedConnectionID else { return }
            await perform(.init(action: .list), account: account)
        }
        .onReceive(NotificationCenter.default.publisher(for: .finderTrashChanged)) { note in
            if note.object as? String == model.savedConnectionID { revision += 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // A protection rule is normally added in Finder while this panel is still open.
            if !busy && state != nil { revision += 1 }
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
            Text("将移除“\(folder.path.last ?? "")”的删除保护与增强校验规则。其他文件夹的规则继续生效。已有删除记录保留至各自到期日。")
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
                Text("增强校验会在上传后回读整个文件，对比 SHA-256。开启后会增加流量和传输时间。")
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
            Button("关闭保护…") { askDisable = folder }
                .mochiSecondaryControl().controlSize(.small).disabled(busy || readOnly)
        }.padding(.vertical, 2)
    }

    private func history(_ state: FinderTrashSnapshot) -> some View {
        let ready = state.items.filter { $0.ready && $0.expires > Date() }.count
        let expired = state.items.filter { $0.expires <= Date() }.count
        let used = state.items.compactMap(\.bytes).filter { $0 > 0 }.reduce(Int64(0)) { a, b in a > Int64.max - b ? Int64.max : a + b }
        let partial = state.items.contains { $0.bytes == nil }
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("删除记录").font(Workbench.section).accessibilityAddTraits(.isHeader)
                Spacer()
                if !state.items.isEmpty {
                    Text("\(ready) 项可恢复" + (expired > 0 ? " · \(expired) 项已到期" : "") +
                         (used > 0 ? " · 云端占用" + (partial ? "至少 " : " ") + WorkspaceFormat.bytes(used) : ""))
                        .font(Workbench.meta.monospacedDigit()).foregroundStyle(Workbench.stone)
                }
            }
            if state.items.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "tray").font(.system(size: 26)).foregroundStyle(Workbench.accent)
                    Text(state.folders.isEmpty ? "开启保护后可撤销删除" : "暂无待恢复的项目").font(Workbench.label)
                    Text("仅保护这台 Mac 通过访达删除的项目。恢复副本占用云端空间，7 天后自动清理。")
                        .font(Workbench.note).foregroundStyle(Workbench.stone)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                }.frame(maxWidth: .infinity).padding(.horizontal, 20).padding(.vertical, 34).mochiPaper()
            } else {
                Text("仅列出这台 Mac 通过访达删除的受保护项目。恢复副本到期后自动清理。")
                    .font(Workbench.note).foregroundStyle(Workbench.stone)
                LazyVStack(spacing: 10) {
                    ForEach(state.items) { entry in
                        HStack(spacing: 14) {
                            FileGlyph(name: entry.path.last ?? "", directory: entry.directory, side: 32)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.path.last ?? "").font(Workbench.label).lineLimit(1).truncationMode(.middle)
                                Text(parentPath(entry.path)).lineLimit(2).textSelection(.enabled)
                                    .font(Workbench.note).foregroundStyle(Workbench.stone)
                                Text("删除 " + entry.deleted.formatted(date: .numeric, time: .shortened)
                                     + " · 到期 " + entry.expires.formatted(date: .numeric, time: .shortened))
                                    .font(Workbench.meta.monospacedDigit()).foregroundStyle(Workbench.stone)
                                if let detail = entry.detail {
                                    Text(detail).font(Workbench.note).foregroundStyle(Workbench.warning)
                                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                                }
                            }
                            Spacer()
                            if entry.ready && entry.expires > Date() {
                                Button("恢复到原位置") { act(.init(action: .restore, id: entry.id)) }
                                    .mochiSecondaryControl().disabled(busy || readOnly)
                            }
                        }.padding(16).mochiPaper()
                    }
                }
            }
        }
    }

    private func parentPath(_ components: [String]) -> String {
        "123云盘" + components.dropLast().map { "/" + $0 }.joined()
    }

    private func act(_ request: FinderTrashRequest) {
        guard !busy, let account = model.savedConnectionID else { return }
        Task { await perform(request, account: account) }
    }

    private func perform(_ request: FinderTrashRequest, account: String) async {
        guard !busy else { return }
        busy = true
        message = nil
        defer { busy = false }
        do {
            let result = try await NativeProviderHost.protectedTrash(account: account, request)
            guard account == model.savedConnectionID, !Task.isCancelled else { return }
            state = result
            failed = false
            switch request.action {
            case .restore: message = "已恢复到原位置。"
            case .enableVerification: message = "已开启增强校验，后续上传将回读云端文件。"
            case .disableVerification: message = "已移除这条增强校验规则，删除保护仍然生效。"
            case .unprotect: message = "已关闭这条保护规则。"
            case .list, .rules: break
            }
        } catch {
            guard account == model.savedConnectionID, !Task.isCancelled else { return }
            failed = true
            message = error.localizedDescription
        }
    }
}
