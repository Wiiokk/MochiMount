import AppKit
import SwiftUI
import UserNotifications

private extension FinderOfflineFolder {
    var statusLabel: String {
        if !finished { return tr("正在扫描") }
        if problems > 0 { return tr("\(problems) 项需检查") }
        if isReady { return localOnly == true ? tr("本机已就绪") : tr("已可离线使用") }
        if files == ready && waitingDirectories > 0 { return tr("等待目录就绪") }
        return tr("正在准备")
    }

    var byteSummary: String {
        let qualifier = bytesComplete ? "" : tr("至少 ")
        let available = unknownSizes > 0 ? tr("已知就绪大小") : tr("已就绪")
        return tr("\(available) \(WorkspaceFormat.bytes(readyBytes)) · 总计\(qualifier)\(WorkspaceFormat.bytes(knownBytes)) · 待就绪\(qualifier)\(WorkspaceFormat.bytes(remainingBytes))")
    }
}

/// Keep a user-requested fill alive when navigating to another page. A queued
/// download is never presented as offline-ready until a separate vnode check passes.
@MainActor private final class OfflineRun: ObservableObject {
    static let shared = OfflineRun()
    @Published var account: String?
    @Published var message = ""
    @Published var task: Task<Void, Never>?
    @Published var revision = 0

    func start(_ folders: [FinderOfflineFolder], account: String, notify: Bool) {
        let queue = OfflineQueue(folders)
        guard queue.count > 0, task == nil else { return }
        self.account = account
        message = tr("正在准备 \(queue.count) 项下载…")
        task = Task {
            defer { task = nil; revision += 1 }
            let permitted = notify && Bundle.main.bundleURL.pathExtension == "app"
            var canNotify = false
            if permitted { canNotify = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])) == true }
            var requested = 0, skipped = 0
            let targets = Set(queue.batches.map(\.folder))
            do {
                for (i, batch) in queue.batches.enumerated() {
                    try Task.checkCancellation()
                    guard NetworkPolicy.shared.online else { throw URLError(.notConnectedToInternet) }
                    message = tr("第 \(i + 1) / \(queue.batches.count) 批 · 已请求 \(requested) 项 · 跳过 \(skipped) 项")
                    let report = try await NativeProviderHost.cacheTool(account: account, .init(action: .fill, folder: batch.folder, targets: batch.targets))
                    requested += report.accepted ?? 0
                    skipped += report.skipped ?? 0
                }
                revision += 1
                let summary = tr("访达已接收 \(requested) 项 · 跳过 \(skipped) 项。")
                message = summary + (notify && !canNotify ? tr("系统通知未开启，请查看本机检查结果。") : tr("以本机检查结果为准。"))
                guard canNotify else { return }
                let deadline = Date().addingTimeInterval(24 * 3600)
                while Date() < deadline {
                    try await Task.sleep(for: .seconds(12))
                    let snapshot = try await NativeProviderHost.offlineReadiness(account: account, refresh: false, localOnly: true)
                    guard !snapshot.scanning else { continue }
                    let present = snapshot.folders.filter { targets.contains($0.id) }
                    guard present.count == targets.count, snapshot.error == nil else {
                        message = tr("保留项目发生变化或检查失败，已停止通知。请重新检查。")
                        return
                    }
                    guard present.allSatisfy(\.isReady) else {
                        message = summary + tr("正在等待本机副本就绪，可切换到其他页面。")
                        continue
                    }
                    let content = UNMutableNotificationContent()
                    content.title = tr("出发前检查完成")
                    content.body = tr("按上次清单，本次所选的 \(targets.count) 项均已在本机就绪。")
                    try Task.checkCancellation()
                    try await UNUserNotificationCenter.current().add(.init(identifier: "departure-" + UUID().uuidString, content: content, trigger: nil))
                    message = tr("本次所选项目均已在本机就绪。")
                    return
                }
                message = tr("等待已超过 24 小时，请重新检查未就绪的项目。")
            } catch {
                message = Task.isCancelled ? tr("已停止后续请求与通知。访达已接收的下载仍会继续。") : tr("已请求 \(requested) 项。\(error.localizedDescription)")
            }
        }
    }
}

@MainActor private final class OfflineCardState: ObservableObject {
    @Published var snapshot: FinderOfflineSnapshot?
    @Published var failure: String?
    @Published var actionMessage: String?
    @Published var actionBusy = false
    @Published var revision = 0
    @Published var review: [FinderOfflineFolder] = []
    @Published var localOnly: Bool?
    @Published var showAll = false
    @Published var approveScan = false
}

@MainActor struct FinderOfflineCard: View {
    let account: String
    @StateObject private var state = OfflineCardState()
    @ObservedObject private var network = NetworkPolicy.shared
    @ObservedObject private var run = OfflineRun.shared

    private var folders: [FinderOfflineFolder] { state.snapshot?.folders ?? [] }
    private var scanning: Bool { state.snapshot?.scanning == true || state.actionBusy }
    private var busy: Bool { scanning || run.task != nil }
    private var queue: [FinderOfflineFolder] { folders.filter { !$0.retryTargets.isEmpty } }
    private func refresh(local: Bool) {
        state.localOnly = local
        state.revision += 1
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Label(tr("出发前检查"), systemImage: "suitcase").font(Workbench.section)
                if scanning { ProgressView().controlSize(.small).accessibilityLabel(tr("检查中")) }
                Spacer()
                Button(tr("仅查本机")) { refresh(local: true) }.mochiSecondaryControl()
                Button(tr("联网检查")) {
                    if network.deferBackground { state.approveScan = true } else { refresh(local: false) }
                }.mochiSecondaryControl().disabled(!network.online)
            }.controlSize(.small)
            if let failure = state.failure ?? state.snapshot?.error {
                Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(Workbench.warning)
            } else if let snapshot = state.snapshot, folders.isEmpty && !snapshot.scanning {
                Text(tr("在访达中为文件或文件夹选择「长期保留」或「保留到指定日期」，联网检查后即可离线复查。")).font(Workbench.note).foregroundStyle(Workbench.stone)
            } else if folders.isEmpty {
                Text(tr("正在读取访达的保留记录…")).font(Workbench.note).foregroundStyle(Workbench.stone)
            } else {
                HStack {
                    let ready = folders.filter(\.isReady).count
                    Text(tr("\(ready) / \(folders.count) 项就绪")).font(Workbench.label).monospacedDigit()
                    Spacer()
                    if run.task != nil && run.account == account {
                        Button(tr("停止后续请求与通知")) { run.task?.cancel() }.mochiSecondaryControl()
                    } else if !queue.isEmpty {
                        Button(tr("补齐全部…")) { state.review = queue }.buttonStyle(MochiButtonStyle()).disabled(busy || !network.online)
                    }
                }.controlSize(.small)
                Text(folders.contains { $0.localOnly == true } ? tr("按已保存的清单检查本机副本，无法确认云端最新版本。") :
                     tr("检查本机副本和云端目录、大小。文件内容请另用「验证云端副本」。"))
                    .font(Workbench.note).foregroundStyle(Workbench.stone)
                let sorted = folders.sorted { !$0.isReady && $1.isReady }
                ForEach(state.showAll ? sorted : Array(sorted.prefix(4))) { folder in
                    Divider()
                    OfflineFolderRow(folder: folder, scanning: scanning, busy: busy, online: network.online, fill: { state.review = [folder] }) { item, retry in
                        if retry {
                            var selection = FinderOfflineFolder(id: folder.id, name: folder.name, finished: true)
                            selection.detail(id: item, path: folder.name, message: "", retry: true, problem: false)
                            selection.unknownSizes = 1
                            state.review = [selection]
                        } else { reveal(folder.id, item: item) }
                    }
                }
                if sorted.count > 4 {
                    Button(state.showAll ? tr("收起") : tr("查看全部 \(sorted.count) 项")) { state.showAll.toggle() }
                        .mochiSecondaryControl().controlSize(.small)
                }
            }
            if let date = state.snapshot?.checkedAt {
                Text(tr("最近检查 ") + date.formatted(date: .abbreviated, time: .standard)).font(Workbench.meta).foregroundStyle(Workbench.stone)
            }
            if run.account == account && !run.message.isEmpty { Text(run.message).font(Workbench.note).foregroundStyle(Workbench.stone) }
            if let message = state.actionMessage { Text(message).font(Workbench.note).foregroundStyle(Workbench.stone) }
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading).mochiPaper()
        .alert(tr("现在读取云端目录？"), isPresented: $state.approveScan) {
            Button(tr("取消"), role: .cancel) {}
            Button(tr("联网检查")) { refresh(local: false) }
        } message: { Text(tr("当前策略已延后后台检查。本次会主动联网更新离线清单。")) }
        .alert(tr("补齐离线文件？"), isPresented: Binding(get: { !state.review.isEmpty }, set: { if !$0 { state.review = [] } }), presenting: state.review) { items in
            Button(tr("取消"), role: .cancel) {}
            Button(tr("请求下载")) { run.start(items, account: account, notify: false) }
            Button(tr("补齐并通知我")) { run.start(items, account: account, notify: true) }
        } message: { items in
            let plan = OfflineQueue(items)
            let bytes = plan.estimate == 0 && plan.partial ? tr("流量待定") : tr("预计") + (plan.partial ? tr("至少 ") : "") + WorkspaceFormat.bytes(plan.estimate)
            Text(tr("共 \(plan.count) 项，分 \(plan.batches.count) 批请求下载。\(bytes)，实际流量由访达调度决定。") +
                 (network.deferBackground ? tr("当前已推迟后台传输，继续将主动请求下载。") : "") +
                 tr("通知按本机清单核对，请保持应用运行。"))
        }
        .onChange(of: run.revision) { _, _ in if account == run.account { refresh(local: true) } }
        .onChange(of: network.deferBackground) { _, value in if value { refresh(local: true) } }
        .task(id: state.revision) {
            var force = state.revision > 0
            var local = state.localOnly ?? network.deferBackground
            while !Task.isCancelled {
                do {
                    let next = try await NativeProviderHost.offlineReadiness(account: account, refresh: force, localOnly: local)
                    try Task.checkCancellation()
                    state.snapshot = next
                    state.failure = nil
                    if !next.scanning, !next.folders.allSatisfy(\.isReady),
                       next.folders.allSatisfy({ $0.manifestDate != nil }) { local = true }
                    if !next.scanning, next.folders.allSatisfy(\.isReady) { local = true }
                } catch {
                    guard !Task.isCancelled else { return }
                    state.failure = error.localizedDescription
                    break
                }
                force = false
                let ready = state.snapshot?.folders.allSatisfy(\.isReady) == true
                try? await Task.sleep(for: .seconds(state.snapshot?.scanning == true ? 2 : (ready ? 60 : 12)))
            }
        }
    }

    private func reveal(_ folder: String, item: String) {
        guard !state.actionBusy else { return }
        state.actionBusy = true
        state.actionMessage = nil
        Task {
            defer { state.actionBusy = false }
            do { try await NativeProviderHost.offlineTarget(account: account, folder: folder, item: item, retry: false) }
            catch { state.actionMessage = error.localizedDescription }
        }
    }
}

private struct OfflineFolderRow: View {
    let folder: FinderOfflineFolder
    let scanning: Bool
    let busy: Bool
    let online: Bool
    let fill: () -> Void
    let action: (String, Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: folder.singleFile == true ? "doc" : (folder.isReady ? "folder.badge.checkmark" : "folder")).foregroundStyle(Workbench.accent)
                Text(folder.name).lineLimit(1).truncationMode(.middle).fontWeight(.semibold)
                Spacer()
                if !folder.isReady, let percent = folder.readinessPercent {
                    Text("\(percent)%").monospacedDigit().font(.body.weight(.semibold))
                }
                if !folder.retryTargets.isEmpty {
                    Button(tr("补齐…"), action: fill).controlSize(.small).mochiSecondaryControl().disabled(busy || scanning || !online)
                }
                if folder.isReady {
                    Label(folder.statusLabel, systemImage: "checkmark.circle.fill").foregroundStyle(Workbench.verified).font(Workbench.note)
                } else {
                    Text(!scanning && !folder.finished ? tr("未完成检查") : folder.statusLabel)
                        .foregroundStyle(folder.problems > 0 ? Workbench.warning : Workbench.stone).font(Workbench.note)
                }
            }
            HStack {
                if folder.isReady {
                    Text(folder.singleFile == true ? WorkspaceFormat.bytes(folder.readyBytes) :
                        tr("\(folder.files) 个文件 · ") + WorkspaceFormat.bytes(folder.readyBytes)).monospacedDigit()
                }
                if let date = folder.manifestDate {
                    Text((folder.localOnly == true ? tr("本机清单 · ") : tr("联网检查 · ")) + date.formatted(date: .abbreviated, time: .shortened))
                }
            }.font(Workbench.meta).foregroundStyle(Workbench.stone)
            if let warning = folder.inventoryWarning { Text(warning).font(Workbench.note).foregroundStyle(Workbench.warning) }
            if folder.overflow == true { Text(tr("本次最多补齐 8,192 项，完成后可继续检查并补齐。")).font(Workbench.note).foregroundStyle(Workbench.stone) }
            if let until = folder.keepUntil {
                Text(tr("离线保留至 ") + until.addingTimeInterval(-1).formatted(date: .abbreviated, time: .omitted))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !folder.isReady, folder.files > 0 {
                ProgressView(value: Double(folder.ready), total: Double(folder.files)).tint(Workbench.storageFreeable)
                    .accessibilityLabel(tr("文件就绪进度"))
                Text(tr("\(folder.ready) / \(folder.files) 个\(folder.finished && folder.unreadDirectories == 0 ? "" : tr("已发现"))文件就绪"))
                    .font(.callout).monospacedDigit()
                Text(folder.byteSummary).font(Workbench.note).monospacedDigit().foregroundStyle(Workbench.stone)
                    .help(tr("按完整文件计算。下载中的文件在访达保留完成后计入就绪大小。"))
            }
            if folder.unknownSizes + folder.unreadDirectories > 0 {
                Text(tr("\(folder.unknownSizes) 个文件大小未知 · \(folder.unreadDirectories) 个目录未能完整读取")).font(.caption).foregroundStyle(.secondary)
            }
            if folder.detailCount > 0 {
                DisclosureGroup(tr("查看待处理项目（\(folder.detailCount)）")) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(folder.details.sorted { $0.isProblem && !$1.isProblem }) { detail in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(detail.path).lineLimit(2).truncationMode(.middle)
                                    Text(detail.message).foregroundStyle(.secondary).textSelection(.enabled)
                                }
                                Spacer()
                                Button(detail.targetsParent ? tr("定位上级") : tr("定位")) { action(detail.target, false) }
                                if detail.canRetry { Button(tr("请求下载…")) { action(detail.target, true) }.disabled(!online) }
                            }.buttonStyle(MochiButtonStyle(paper: true)).controlSize(.small).disabled(busy)
                        }
                        if folder.detailCount > folder.details.count {
                            Text(tr("显示其中 \(folder.details.count) 项，优先显示异常。")).foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
                }.font(Workbench.note)
            }
        }
    }
}
