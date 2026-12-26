import AppKit
import SwiftUI

/// A path in an external URL is never trusted. File Provider issues a
/// short-lived single-use ticket and checks the Finder ID for every operation.
@MainActor final class FinderInspector: NSObject, NSWindowDelegate {
    private static var controllers: [UUID: FinderInspector] = [:]
    private let ticket: UUID
    private let window: NSWindow

    static func show(cloud: CloudModel, workspace: WorkspaceModel, ticket: UUID) {
        if let prior = controllers[ticket] { prior.window.makeKeyAndOrderFront(nil); return }
        let panel = FinderInspector(cloud: cloud, workspace: workspace, ticket: ticket)
        controllers[ticket] = panel
        NSApp.activate()
        panel.window.makeKeyAndOrderFront(nil)
    }

    private init(cloud: CloudModel, workspace: WorkspaceModel, ticket: UUID) {
        self.ticket = ticket
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 472, height: 516),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        super.init()
        window.title = tr("MochiMount 文件信息")
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        let view = NSHostingView(rootView: FileInfoView(cloud: cloud, workspace: workspace, ticket: ticket, account: cloud.savedConnectionID))
        view.sizingOptions = []
        window.contentView = view
        window.contentMinSize = NSSize(width: 432, height: 365)
        window.center()
        window.delegate = self
    }
    func windowWillClose(_ notification: Notification) { Self.controllers[ticket] = nil }
}

@MainActor struct FileInfoView: View {
    @ObservedObject var cloud: CloudModel
    let workspace: WorkspaceModel
    let ticket: UUID
    let account: String?
    @ViewState var info: CacheInspectorSnapshot?
    @ViewState var target: FinderVerificationTarget?
    @ViewState var baseline: UploadBaseline?
    @ViewState var protection: FinderTrashSnapshot?
    @ViewState var digest: UploadFingerprint?
    @ViewState private var checked: Date?
    @ViewState private var task: Task<Void, Never>?
    @ViewState private var notice = ""
    @ViewState private var confirmation: Operation?
    @ViewState private var progress = ""

    private enum Operation: String, Identifiable {
        case verify = "核验云端内容", release = "移除下载"
        var id: String { rawValue }
    }
    private var current: Bool { account != nil && cloud.savedConnectionID == account }
    private var busy: Bool { task != nil }

    var body: some View {
        VStack(spacing: 0) {
            if current, let info {
                HStack(spacing: 14) {
                    FileGlyph(name: info.path.last ?? "", directory: info.directory, side: 44)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(info.path.last ?? "").font(Workbench.title).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                        Text(([tr("123云盘")] + Array(info.path.dropLast())).joined(separator: " › "))
                            .lineLimit(1).truncationMode(.middle).font(Workbench.note).foregroundStyle(Workbench.stone)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    Button { reload() } label: { Image(systemName: "arrow.clockwise") }
                        .mochiSecondaryControl().help(tr("刷新文件信息")).disabled(busy)
                }.padding(20)
                ScrollView {
                    VStack(spacing: 14) {
                        stateCard(info)
                        safetyCard(info)
                    }.padding(.horizontal, 20).padding(.bottom, 14)
                }
            } else if current && notice.isEmpty {
                Spacer()
                ProgressView(tr("正在读取访达记录…"))
                Spacer()
            } else {
                Spacer()
                Label(current ? notice : tr("连接已切换，请在访达中重新选择。"), systemImage: "exclamationmark.circle")
                    .font(Workbench.label).padding(20)
                Spacer()
            }
            if !busy, current, info != nil, !notice.isEmpty {
                Text(notice).font(Workbench.note).foregroundStyle(Workbench.warning).padding(.horizontal, 20).padding(.bottom, 12)
            }
            Divider()
            HStack(spacing: 10) {
                if busy {
                    ProgressView().controlSize(.small)
                    Text(progress).font(Workbench.note)
                    Spacer()
                    Button(tr("停止等待")) { task?.cancel() }.mochiSecondaryControl()
                } else if current, let info {
                    Button(info.permanent ? tr("取消长期保留") : tr("长期保留")) { reload(info.permanent ? .unpin : .retain) }
                        .mochiSecondaryControl().disabled(info.inherited && !info.permanent)
                    if info.cachedRow?.selectable == true {
                        Button(tr("移除下载…")) { confirmation = .release }.mochiSecondaryControl()
                    }
                    Spacer()
                    Button(tr("在访达定位")) { reload(reveal: true) }.buttonStyle(MochiButtonStyle())
                }
            }.padding(.horizontal, 20).frame(minHeight: 58)
        }.foregroundStyle(Workbench.ink).background(Workbench.background)
        .onAppear { if info == nil, task == nil { reload() } }
        .onDisappear { task?.cancel() }
        .onChange(of: cloud.savedConnectionID) { _, _ in if !current { task?.cancel() } }
        .alert(MochiLanguage.label(confirmation?.rawValue ?? ""), isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
               presenting: confirmation) { action in
            Button(tr("取消"), role: .cancel) { }
            Button(tr("继续")) { reload(operation: action) }
        } message: { action in
            Text((action == .release ? tr("核验本机与云端内容后只移除访达下载。云端文件会保留。") : tr("下载并计算云端 SHA-256。")) +
                 tr("需要读取 ") + (info?.size.map(WorkspaceFormat.bytes) ?? tr("完整文件")) + tr("。"))
        }
    }

    private func stateCard(_ value: CacheInspectorSnapshot) -> some View {
        VStack(spacing: 10) {
            HStack {
                Label(value.directory ? tr("文件夹") : value.local.map { $0 ? tr("已下载") : tr("仅在云端") } ?? tr("状态待确认"),
                      systemImage: value.directory ? "folder" : value.local == true ? "checkmark.circle" : "icloud")
                    .foregroundStyle(value.local == true ? Workbench.verified : Workbench.accent)
                Spacer()
                Text(value.size.flatMap { value.directory ? nil : WorkspaceFormat.bytes($0) } ?? "")
            }.font(Workbench.section)
            Divider()
            if !value.directory {
                line(tr("本机占用"), value.allocated.map(WorkspaceFormat.bytes) ?? (value.local == false ? tr("未下载") : tr("未知")))
            }
            if let date = value.modified { line(tr("云端修改 · 索引"), date.formatted()) }
            if let access = value.accessed { line(tr("最近访问"), access.formatted()) }
            line(tr("保留策略"), retention(value))
            if value.recentUses >= 3 && !value.inherited && !value.permanent && value.until == nil {
                Label(tr("近七天常用，建议长期保留。"), systemImage: "pin").font(Workbench.note)
                    .foregroundStyle(Workbench.accent).frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(16).mochiPaper()
    }
    private func retention(_ value: CacheInspectorSnapshot) -> String {
        if value.permanent { return tr("长期保留") }
        if value.inherited { return tr("由上级文件夹保留") }
        if let until = value.until { return tr("保留至 ") + until.formatted() }
        if value.excluded { return tr("排除自动清理") }
        let hours = value.smart?.hours(name: value.path.last ?? "", fallback: cloud.savedFinderCacheHours, frequent: value.recentUses >= 3)
            ?? cloud.savedFinderCacheHours
        return value.directory ? tr("依照文件策略") : tr("闲置 \(hours) 小时后可清理")
    }
    private func safetyCard(_ value: CacheInspectorSnapshot) -> some View {
        VStack(spacing: 10) {
            line(tr("删除保护"), protection.map { $0.protects(value.path, directory: value.directory) ? tr("已开启") : tr("未开启") } ?? tr("暂不可用"))
            if let rules = protection {
                let count = rules.items.count { $0.isVersion == true && $0.ready && $0.path == value.path && $0.expires > Date() }
                let cap = rules.versionRule(for: value.path)?.history?.count
                line(tr("历史版本"), (cap.map { tr("保留 \($0) 版") } ?? tr("未开启")) + (value.directory ? "" : tr(" · 现有 \(count) 版")))
            }
            if !value.directory {
                Divider()
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        if let digest, let checked {
                            Text(baseline.map { $0.fingerprint == digest ? tr("内容与上传时一致") : tr("内容与上传时不同") } ?? tr("已计算云端指纹"))
                                .foregroundStyle(baseline?.fingerprint == digest ? Workbench.verified : Workbench.ink)
                            Text(checked.formatted()).font(Workbench.meta).foregroundStyle(Workbench.stone)
                        } else {
                            Text(baseline == nil ? tr("暂无原件指纹") : tr("可与上传时原件核对"))
                        }
                    }.font(Workbench.label)
                    Spacer()
                    Button(baseline == nil ? tr("计算云端指纹…") : tr("核验内容…")) { confirmation = .verify }
                        .mochiSecondaryControl().disabled(busy)
                }
                if let digest {
                    Text(digest.hex).font(Workbench.meta.monospaced()).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }.padding(16).mochiPaper()
    }
    private func line(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(label).font(Workbench.note).foregroundStyle(Workbench.stone)
            Spacer(minLength: 4)
            Text(value).font(Workbench.label.monospacedDigit()).multilineTextAlignment(.trailing)
        }
    }
    private func release(_ row: CacheResident, account: String, path: [String], id: String) async throws -> CacheToolResult {
        guard row.id == id, row.path == path, current else { throw FileCacheError.remoteChanged }
        var reply = try await NativeProviderHost.cacheTool(account: account, .init(action: .release, row: row))
        guard reply.needsReadPermission == true else { return reply }
        try Task.checkCancellation()
        let denied = CloudFailure(tr("访达扩展无法读取这份下载，已保留副本。请在系统设置中检查文件访问权限。"))
        guard current, let root = cloud.mountedPath, let protection else { throw denied }
        let expected = try BrowserSafety.finderSelection(path, in: URL(fileURLWithPath: root), rules: protection)
        for askUser in [false, true] {
            try Task.checkCancellation()
            guard current, root == cloud.mountedPath else { throw FileCacheError.remoteChanged }
            let selected: URL
            if askUser {
                progress = tr("等待授权…")
                let picker = NSOpenPanel()
                picker.title = tr("授权读取下载副本")
                picker.message = tr("扩展没有读取权限。请选择「") + row.name + tr("」本身，授权只用于本次移除前的核验。")
                picker.directoryURL = expected.deletingLastPathComponent()
                picker.prompt = tr("授权并继续核验")
                picker.allowsMultipleSelection = false
                picker.canChooseDirectories = false
                picker.resolvesAliases = false
                guard picker.runModal() == .OK, let file = picker.url else { throw CancellationError() }
                selected = file
            } else { selected = expected }
            try Task.checkCancellation()
            guard current, root == cloud.mountedPath,
                  selected.standardizedFileURL.pathComponents == expected.standardizedFileURL.pathComponents else {
                throw CloudFailure(tr("选择的不是原来的访达文件，已保留副本。"))
            }
            let granted = selected.startAccessingSecurityScopedResource()
            defer { if granted { selected.stopAccessingSecurityScopedResource() } }
            var info = stat()
            guard lstat(selected.path, &info) == 0 else { continue }
            guard row.sameInspectorFile(info) else { throw CloudFailure(tr("本机文件已变化，请刷新文件信息后重试。")) }
            // A normal bookmark carries ephemeral IPC scope. This URL and its
            // grant live only for this request. File Provider hashes it itself.
            guard let bookmark = try? selected.bookmarkData(options: []) else { continue }
            progress = tr("正在核验本机和云端内容…")
            reply = try await NativeProviderHost.cacheTool(account: account, .init(action: .release, row: row, readBookmark: bookmark))
            if reply.needsReadPermission != true { return reply }
        }
        throw denied
    }

    private func reload(_ action: CacheToolRequest.Action = .inspect, reveal: Bool = false, operation: Operation? = nil) {
        guard !busy, current, let account else { return }
        notice = ""
        progress = operation == nil ? tr("正在更新访达状态…") : tr("正在回读云端文件…")
        task = Task {
            defer { task = nil }
            do {
                if target == nil { target = try await NativeProviderHost.verificationTarget(account: account, ticket: ticket) }
                guard let target, current, target.purpose == "fileinfo", let id = target.itemID,
                      let endpoint = cloud.savedProfile?.endpoint else { throw FileCacheError.remoteChanged }
                let path = try BrowserSafety.relative(target.remote, endpoint: endpoint)
                guard !BrowserSafety.possibleVault(path) else { throw FileCacheError.unsafe }
                if operation == .release, let cached = info?.cachedRow {
                    let result = try await release(cached, account: account, path: path, id: id)
                    if result.released != true { notice = tr("访达暂未确认释放，请稍后刷新。") }
                    workspace.refreshCacheUsage()
                }
                guard current else { throw FileCacheError.remoteChanged }
                let fresh = try await NativeProviderHost.cacheTool(account: account, .init(action: action, folder: id, expectedPath: path))
                guard current, let state = fresh.inspector else { throw FileCacheError.remoteChanged }
                info = state
                digest = nil
                baseline = try? AppUploadBaselines().latest(for: target, account: account)
                protection = try? await NativeProviderHost.protectedTrash(account: account, .init(action: .list))
                try Task.checkCancellation()
                guard current else { throw FileCacheError.remoteChanged }
                if reveal, let root = cloud.mountedPath, let protection {
                    let url = try BrowserSafety.finderSelection(path, in: URL(fileURLWithPath: root), rules: protection)
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } else if reveal { notice = tr("暂时无法在访达定位，请重新检查连接。") }
                if operation == .verify {
                    let c = try cloud.accessCredentials()
                    guard c.connectionID == account, let entry = try await DAVFiles.metadata(at: target.remote, credentials: c),
                          !entry.isDirectory else { throw FileCacheError.remoteChanged }
                    let proof = try await ManagedUpload.readback(entry, credentials: c) { _, _ in }
                    try Task.checkCancellation()
                    guard current else { throw FileCacheError.remoteChanged }
                    digest = proof
                    checked = Date()
                    if let baseline { workspace.recordContentCheck(target: target, account: account, baseline: baseline, readback: proof) }
                }
            } catch is CancellationError { notice = tr("已停止等待，刷新可查看当前状态。") }
            catch { notice = error.localizedDescription }
        }
    }
}
