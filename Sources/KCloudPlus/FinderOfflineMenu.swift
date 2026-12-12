import AppKit
import SwiftUI
import UserNotifications

private extension FinderOfflineFolder {
    var statusLabel: String {
        if !finished { return "正在扫描" }
        if problems > 0 { return "\(problems) 项需检查" }
        if isReady { return localOnly == true ? "本机已就绪" : "已可离线使用" }
        if files == ready && waitingDirectories > 0 { return "等待目录就绪" }
        return "正在准备"
    }

    var byteSummary: String {
        let qualifier = bytesComplete ? "" : "至少 "
        let available = unknownSizes > 0 ? "已知就绪大小" : "已就绪"
        return "\(available) \(WorkspaceFormat.bytes(readyBytes)) · 总计\(qualifier)\(WorkspaceFormat.bytes(knownBytes)) · 待就绪\(qualifier)\(WorkspaceFormat.bytes(remainingBytes))"
    }
}

@MainActor final class FinderOfflineMenu {
    let item = NSMenuItem()
    private var poll: Task<Void, Never>?
    private var key: String?

    func open(_ cloud: CloudModel) {
        close()
        guard cloud.nativeFinderEnabled, let account = cloud.savedConnectionID else { return }
        key = account
        item.title = "出发前检查 · 正在检查…"
        poll = Task {
            while !Task.isCancelled, cloud.nativeFinderEnabled, cloud.savedConnectionID == account {
                do {
                    let snapshot = try await NativeProviderHost.offlineReadiness(account: account, refresh: false, localOnly: true)
                    guard !Task.isCancelled, cloud.savedConnectionID == account, cloud.nativeFinderEnabled else { return }
                    if let error = snapshot.error {
                        item.title = "出发前检查 · 暂时无法检查"
                        item.toolTip = NetworkPolicy.shared.privateMenu ? nil : error
                    } else if let folder = snapshot.folders.first {
                        let ready = snapshot.folders.filter(\.isReady).count
                        let amount = folder.bytesComplete ? "剩余 " + WorkspaceFormat.bytes(folder.remainingBytes) : "剩余大小未定"
                        let summary = snapshot.folders.count == 1 ? "\(folder.ready)/\(folder.files) · " + (folder.isReady ? folder.statusLabel : amount + (folder.problems > 0 ? " · \(folder.problems) 项异常" : "")) :
                            "\(ready)/\(snapshot.folders.count) 项已就绪"
                        item.title = "出发前检查 · " + summary
                        item.toolTip = NetworkPolicy.shared.privateMenu ? nil : folder.name + " · " + folder.byteSummary
                    } else {
                        item.title = snapshot.scanning ? "出发前检查 · 正在扫描…" : "出发前检查 · 尚无保留项目"
                        item.toolTip = nil
                    }
                } catch {
                    guard !Task.isCancelled, cloud.savedConnectionID == account, cloud.nativeFinderEnabled else { return }
                    item.title = "出发前检查 · 暂时无法检查"
                    item.toolTip = NetworkPolicy.shared.privateMenu ? nil : error.localizedDescription
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func configure(_ cloud: CloudModel) {
        item.isHidden = !cloud.nativeFinderEnabled
        if key != cloud.savedConnectionID || item.isHidden {
            close()
            item.title = "出发前检查"
            item.toolTip = nil
        }
    }

    func close() { poll?.cancel(); poll = nil; key = nil }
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
        message = "正在准备 \(queue.count) 项下载…"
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
                    message = "第 \(i + 1) / \(queue.batches.count) 批 · 已请求 \(requested) 项 · 跳过 \(skipped) 项"
                    let report = try await NativeProviderHost.cacheTool(account: account, .init(action: .fill, folder: batch.folder, targets: batch.targets))
                    requested += report.accepted ?? 0
                    skipped += report.skipped ?? 0
                }
                revision += 1
                let summary = "访达已接收 \(requested) 项 · 跳过 \(skipped) 项。"
                message = summary + (notify && !canNotify ? "系统通知未开启，请查看本机检查结果。" : "以本机检查结果为准。")
                guard canNotify else { return }
                let deadline = Date().addingTimeInterval(24 * 3600)
                while Date() < deadline {
                    try await Task.sleep(for: .seconds(12))
                    let snapshot = try await NativeProviderHost.offlineReadiness(account: account, refresh: false, localOnly: true)
                    guard !snapshot.scanning else { continue }
                    let present = snapshot.folders.filter { targets.contains($0.id) }
                    guard present.count == targets.count, snapshot.error == nil else {
                        message = "保留项目发生变化或检查失败，已停止通知。请重新检查。"
                        return
                    }
                    guard present.allSatisfy(\.isReady) else {
                        message = summary + "正在等待本机副本就绪，可切换到其他页面。"
                        continue
                    }
                    let content = UNMutableNotificationContent()
                    content.title = "出发前检查完成"
                    content.body = "按上次清单，本次所选的 \(targets.count) 项均已在本机就绪。"
                    try Task.checkCancellation()
                    try await UNUserNotificationCenter.current().add(.init(identifier: "departure-" + UUID().uuidString, content: content, trigger: nil))
                    message = "本次所选项目均已在本机就绪。"
                    return
                }
                message = "等待已超过 24 小时，请重新检查未就绪的项目。"
            } catch {
                message = Task.isCancelled ? "已停止后续请求与通知。访达已接收的下载仍会继续。" : "已请求 \(requested) 项。\(error.localizedDescription)"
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
                Label("出发前检查", systemImage: "suitcase").font(Workbench.section)
                if scanning { ProgressView().controlSize(.small).accessibilityLabel("检查中") }
                Spacer()
                Button("仅查本机") { refresh(local: true) }.mochiSecondaryControl()
                Button("联网检查") {
                    if network.deferBackground { state.approveScan = true } else { refresh(local: false) }
                }.mochiSecondaryControl().disabled(!network.online)
            }.controlSize(.small)
            if let failure = state.failure ?? state.snapshot?.error {
                Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(Workbench.warning)
            } else if let snapshot = state.snapshot, folders.isEmpty && !snapshot.scanning {
                Text("在访达中为文件或文件夹选择「长期保留」或「保留到指定日期」，联网检查后即可离线复查。").font(Workbench.note).foregroundStyle(Workbench.stone)
            } else if folders.isEmpty {
                Text("正在读取访达的保留记录…").font(Workbench.note).foregroundStyle(Workbench.stone)
            } else {
                HStack {
                    let ready = folders.filter(\.isReady).count
                    Text("\(ready) / \(folders.count) 项就绪").font(Workbench.label).monospacedDigit()
                    Spacer()
                    if run.task != nil && run.account == account {
                        Button("停止后续请求与通知") { run.task?.cancel() }.mochiSecondaryControl()
                    } else if !queue.isEmpty {
                        Button("补齐全部…") { state.review = queue }.buttonStyle(MochiButtonStyle()).disabled(busy || !network.online)
                    }
                }.controlSize(.small)
                Text(folders.contains { $0.localOnly == true } ? "按已保存的清单检查本机副本，无法确认云端最新版本。" :
                     "检查本机副本和云端目录、大小。文件内容请另用「验证云端副本」。")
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
                    Button(state.showAll ? "收起" : "查看全部 \(sorted.count) 项") { state.showAll.toggle() }
                        .mochiSecondaryControl().controlSize(.small)
                }
            }
            if let date = state.snapshot?.checkedAt {
                Text("最近检查 " + date.formatted(date: .abbreviated, time: .standard)).font(Workbench.meta).foregroundStyle(Workbench.stone)
            }
            if run.account == account && !run.message.isEmpty { Text(run.message).font(Workbench.note).foregroundStyle(Workbench.stone) }
            if let message = state.actionMessage { Text(message).font(Workbench.note).foregroundStyle(Workbench.stone) }
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading).mochiPaper()
        .alert("现在读取云端目录？", isPresented: $state.approveScan) {
            Button("取消", role: .cancel) {}
            Button("联网检查") { refresh(local: false) }
        } message: { Text("当前策略已延后后台检查。本次会主动联网更新离线清单。") }
        .alert("补齐离线文件？", isPresented: Binding(get: { !state.review.isEmpty }, set: { if !$0 { state.review = [] } }), presenting: state.review) { items in
            Button("取消", role: .cancel) {}
            Button("请求下载") { run.start(items, account: account, notify: false) }
            Button("补齐并通知我") { run.start(items, account: account, notify: true) }
        } message: { items in
            let plan = OfflineQueue(items)
            let bytes = plan.estimate == 0 && plan.partial ? "流量待定" : "预计" + (plan.partial ? "至少 " : "") + WorkspaceFormat.bytes(plan.estimate)
            Text("共 \(plan.count) 项，分 \(plan.batches.count) 批请求下载。\(bytes)，实际流量由访达调度决定。" +
                 (network.deferBackground ? "当前已推迟后台传输，继续将主动请求下载。" : "") +
                 "通知按本机清单核对，请保持应用运行。")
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
                    Button("补齐…", action: fill).controlSize(.small).mochiSecondaryControl().disabled(busy || scanning || !online)
                }
                if folder.isReady {
                    Label(folder.statusLabel, systemImage: "checkmark.circle.fill").foregroundStyle(Workbench.verified).font(Workbench.note)
                } else {
                    Text(!scanning && !folder.finished ? "未完成检查" : folder.statusLabel)
                        .foregroundStyle(folder.problems > 0 ? Workbench.warning : Workbench.stone).font(Workbench.note)
                }
            }
            HStack {
                if folder.isReady {
                    Text(folder.singleFile == true ? WorkspaceFormat.bytes(folder.readyBytes) :
                        "\(folder.files) 个文件 · " + WorkspaceFormat.bytes(folder.readyBytes)).monospacedDigit()
                }
                if let date = folder.manifestDate {
                    Text((folder.localOnly == true ? "本机清单 · " : "联网检查 · ") + date.formatted(date: .abbreviated, time: .shortened))
                }
            }.font(Workbench.meta).foregroundStyle(Workbench.stone)
            if let warning = folder.inventoryWarning { Text(warning).font(Workbench.note).foregroundStyle(Workbench.warning) }
            if folder.overflow == true { Text("本次最多补齐 8,192 项，完成后可继续检查并补齐。").font(Workbench.note).foregroundStyle(Workbench.stone) }
            if let until = folder.keepUntil {
                Text("离线保留至 " + until.addingTimeInterval(-1).formatted(date: .abbreviated, time: .omitted))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !folder.isReady, folder.files > 0 {
                ProgressView(value: Double(folder.ready), total: Double(folder.files)).tint(Workbench.storageFreeable)
                    .accessibilityLabel("文件就绪进度")
                Text("\(folder.ready) / \(folder.files) 个\(folder.finished && folder.unreadDirectories == 0 ? "" : "已发现")文件就绪")
                    .font(.callout).monospacedDigit()
                Text(folder.byteSummary).font(Workbench.note).monospacedDigit().foregroundStyle(Workbench.stone)
                    .help("按完整文件计算。下载中的文件在访达保留完成后计入就绪大小。")
            }
            if folder.unknownSizes + folder.unreadDirectories > 0 {
                Text("\(folder.unknownSizes) 个文件大小未知 · \(folder.unreadDirectories) 个目录未能完整读取").font(.caption).foregroundStyle(.secondary)
            }
            if folder.detailCount > 0 {
                DisclosureGroup("查看待处理项目（\(folder.detailCount)）") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(folder.details.sorted { $0.isProblem && !$1.isProblem }) { detail in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(detail.path).lineLimit(2).truncationMode(.middle)
                                    Text(detail.message).foregroundStyle(.secondary).textSelection(.enabled)
                                }
                                Spacer()
                                Button(detail.targetsParent ? "定位上级" : "定位") { action(detail.target, false) }
                                if detail.canRetry { Button("请求下载…") { action(detail.target, true) }.disabled(!online) }
                            }.buttonStyle(MochiButtonStyle(paper: true)).controlSize(.small).disabled(busy)
                        }
                        if folder.detailCount > folder.details.count {
                            Text("显示其中 \(folder.details.count) 项，优先显示异常。").foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
                }.font(Workbench.note)
            }
        }
    }
}
