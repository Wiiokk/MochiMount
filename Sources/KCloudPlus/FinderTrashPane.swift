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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text("最近删除").font(.title2.bold())
                    Spacer()
                    Button("刷新") { revision += 1 }.disabled(busy || !model.nativeFinderEnabled)
                }
                if let message { Text(message).foregroundStyle(.secondary).textSelection(.enabled) }
                if model.nativeFinderEnabled {
                    GroupBox("受保护的文件夹") {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("在“123云盘”中右键点按文件夹，选择“开启删除保护（7 天）”。从这台 Mac 的访达删除其中的项目后，可在这里恢复。到期后，MochiMount 会在下次维护时清理恢复副本。")
                                .foregroundStyle(.secondary)
                            ForEach(state?.folders ?? []) { folder in
                                HStack {
                                    Label(folder.path.joined(separator: "/"), systemImage: "folder")
                                    Spacer()
                                    Button("关闭保护") { act(.init(action: .unprotect, id: folder.id)) }
                                        .disabled(busy || model.savedReadOnly)
                                }
                            }
                        }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let state, state.items.isEmpty {
                        Text("暂无受保护的删除记录").foregroundStyle(.secondary)
                    }
                    ForEach(state?.items ?? []) { entry in
                        HStack(spacing: 12) {
                            Image(systemName: entry.directory ? "folder" : "doc").foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.path.last ?? "").fontWeight(.semibold)
                                Text("/" + entry.path.joined(separator: "/")).textSelection(.enabled)
                                Text("删除于 " + entry.deleted.formatted(date: .abbreviated, time: .shortened)
                                     + " · 到期 " + entry.expires.formatted(date: .abbreviated, time: .shortened))
                                if let detail = entry.detail { Text(detail) }
                            }.font(.callout)
                            Spacer()
                            Button("恢复到原位置") { act(.init(action: .restore, id: entry.id)) }
                                .disabled(!entry.ready || busy || model.savedReadOnly)
                        }.padding(12).mochiPaper()
                    }
                } else {
                    Text("启用并连接原生访达位置后，可查看本账号的删除保护记录。").foregroundStyle(.secondary)
                }
                if busy { ProgressView().controlSize(.small) }
            }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: revision) {
            guard !busy, model.nativeFinderEnabled, let account = model.savedConnectionID else { return }
            await perform(.init(action: .list), account: account)
        }
        .onReceive(NotificationCenter.default.publisher(for: .finderTrashChanged)) { note in
            if note.object as? String == model.savedConnectionID { revision += 1 }
        }
    }

    private func act(_ request: FinderTrashRequest) {
        guard !busy, let account = model.savedConnectionID else { return }
        Task { await perform(request, account: account) }
    }

    private func perform(_ request: FinderTrashRequest, account: String) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let result = try await NativeProviderHost.protectedTrash(account: account, request)
            guard account == model.savedConnectionID, !Task.isCancelled else { return }
            state = result
            message = request.action == .restore ? "已恢复到原位置。" : nil
        } catch {
            guard account == model.savedConnectionID, !Task.isCancelled else { return }
            message = error.localizedDescription
        }
    }
}
