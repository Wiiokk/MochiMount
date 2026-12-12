import AppKit
import SwiftUI

private extension FinderOfflineFolder {
    var statusLabel: String {
        if !finished { return "正在扫描" }
        if problems > 0 { return "\(problems) 项需检查" }
        if isReady { return "已可离线使用" }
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
        item.title = "文件夹离线状态 · 正在检查…"
        poll = Task {
            while !Task.isCancelled, cloud.nativeFinderEnabled, cloud.savedConnectionID == account {
                do {
                    let snapshot = try await NativeProviderHost.offlineReadiness(account: account, refresh: false)
                    guard !Task.isCancelled, cloud.savedConnectionID == account, cloud.nativeFinderEnabled else { return }
                    if let error = snapshot.error {
                        item.title = "文件夹离线状态 · 暂时无法检查"
                        item.toolTip = error
                    } else if let folder = snapshot.folders.first {
                        let ready = snapshot.folders.filter(\.isReady).count
                        let amount = folder.bytesComplete ? "剩余 " + WorkspaceFormat.bytes(folder.remainingBytes) : "剩余大小未定"
                        let summary = snapshot.folders.count == 1 ? "\(folder.ready)/\(folder.files) · " + (folder.isReady ? folder.statusLabel : amount + (folder.problems > 0 ? " · \(folder.problems) 项异常" : "")) :
                            "\(ready)/\(snapshot.folders.count) 个文件夹就绪"
                        item.title = "文件夹离线状态 · " + summary
                        item.toolTip = folder.name + " · " + folder.byteSummary
                    } else {
                        item.title = snapshot.scanning ? "文件夹离线状态 · 正在扫描…" : "文件夹离线状态 · 尚无保留文件夹"
                        item.toolTip = nil
                    }
                } catch {
                    guard !Task.isCancelled, cloud.savedConnectionID == account, cloud.nativeFinderEnabled else { return }
                    item.title = "文件夹离线状态 · 暂时无法检查"
                    item.toolTip = error.localizedDescription
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func configure(_ cloud: CloudModel) {
        item.isHidden = !cloud.nativeFinderEnabled
        if key != cloud.savedConnectionID || item.isHidden {
            close()
            item.title = "文件夹离线状态"
            item.toolTip = nil
        }
    }

    func close() { poll?.cancel(); poll = nil; key = nil }
}

@MainActor private final class OfflineCardState: ObservableObject {
    @Published var snapshot: FinderOfflineSnapshot?
    @Published var failure: String?
    @Published var actionMessage: String?
    @Published var actionBusy = false
    @Published var revision = 0
    @Published var review: FinderOfflineFolder?
    @Published var fillTask: Task<Void, Never>?
}

@MainActor struct FinderOfflineCard: View {
    let account: String
    @StateObject private var state = OfflineCardState()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("离线就绪助手", systemImage: "pin").font(Workbench.section)
                Spacer()
                if state.snapshot?.scanning == true { ProgressView().controlSize(.small) }
                if state.fillTask != nil {
                    Button("停止补齐") { state.fillTask?.cancel() }.mochiSecondaryControl().controlSize(.small)
                }
                Button { state.revision += 1 } label: { Label("重新检查", systemImage: "arrow.clockwise") }
                    .mochiSecondaryControl().controlSize(.small)
            }
            if let failure = state.failure ?? state.snapshot?.error {
                Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
            } else if let snapshot = state.snapshot, snapshot.folders.isEmpty && !snapshot.scanning {
                Text("在访达中右键点按云盘文件夹，选择「长期保留」或「保留到指定日期」即可查看准备进度。").foregroundStyle(.secondary)
            } else if state.snapshot?.folders.isEmpty != false {
                Text("正在读取访达的保留记录…").foregroundStyle(.secondary)
            }
            if let folders = state.snapshot?.folders {
                ForEach(folders) { folder in
                    Divider()
                    OfflineFolderRow(folder: folder, scanning: state.snapshot?.scanning == true, busy: state.actionBusy, fill: { state.review = folder }) { item, retry in act(folder: folder.id, item: item, retry: retry) }
                }
            }
            if let date = state.snapshot?.checkedAt { Text("最近检查 " + date.formatted(date: .abbreviated, time: .standard)).font(.caption).foregroundStyle(.secondary) }
            if let actionMessage = state.actionMessage { Text(actionMessage).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading).mochiPaper()
        .onDisappear { state.fillTask?.cancel() }
        .alert("补齐「\(state.review?.name ?? "")」？", isPresented: Binding(get: { state.review != nil }, set: { if !$0 { state.review = nil } }), presenting: state.review) { folder in
            Button("取消", role: .cancel) {}
            Button("请求下载") { fill(folder) }
        } message: { folder in
            Text("本批请求 \(folder.retryTargets.count) 项，跳过已就绪、下载中和访达尚未识别的项目。整个文件夹还需\(folder.bytesComplete ? "" : "至少 ")\(WorkspaceFormat.bytes(folder.remainingBytes))。下载由 macOS 调度，可能产生流量。")
        }
        .task(id: state.revision) {
            var force = state.revision > 0
            while !Task.isCancelled {
                do {
                    let next = try await NativeProviderHost.offlineReadiness(account: account, refresh: force)
                    try Task.checkCancellation()
                    state.snapshot = next
                    state.failure = nil
                } catch {
                    guard !Task.isCancelled else { return }
                    state.snapshot = nil
                    state.failure = error.localizedDescription
                }
                force = false
                let interval = state.snapshot?.scanning == true ? 2 : (state.snapshot?.folders.allSatisfy(\.isReady) == true && state.failure == nil ? 30 : 6)
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    private func fill(_ folder: FinderOfflineFolder) {
        guard !state.actionBusy, !folder.retryTargets.isEmpty else { return }
        state.actionBusy = true
        state.fillTask = Task {
            let targets = folder.retryTargets
            var requested = 0, failures = 0
            defer {
                state.actionBusy = false
                state.fillTask = nil
                state.revision += 1
            }
            for (index, item) in targets.enumerated() {
                guard !Task.isCancelled else { break }
                state.actionMessage = "正在请求下载 \(index + 1) / \(targets.count)"
                do {
                    try await NativeProviderHost.offlineTarget(account: account, folder: folder.id, item: item, retry: true)
                    requested += 1
                } catch {
                    if Task.isCancelled { break }
                    failures += 1
                    if failures >= 3 && requested == 0 { break }
                }
            }
            state.actionMessage = "访达已接收 \(requested) 项 · \(failures) 项请求失败 · \(targets.count - requested - failures) 项未请求。请以最新检查为准。"
        }
    }

    private func act(folder: String, item: String, retry: Bool) {
        guard !state.actionBusy else { return }
        state.actionBusy = true
        state.actionMessage = nil
        Task {
            defer { state.actionBusy = false }
            do {
                try await NativeProviderHost.offlineTarget(account: account, folder: folder, item: item, retry: retry)
                if retry { state.actionMessage = "已向访达请求下载。"; state.revision += 1 }
            } catch { state.actionMessage = error.localizedDescription }
        }
    }
}

private struct OfflineFolderRow: View {
    let folder: FinderOfflineFolder
    let scanning: Bool
    let busy: Bool
    let fill: () -> Void
    let action: (String, Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: folder.isReady ? "folder.badge.checkmark" : "folder")
                Text(folder.name).lineLimit(1).truncationMode(.middle).fontWeight(.semibold)
                Spacer()
                if let percent = folder.readinessPercent {
                    Text("\(percent)%").monospacedDigit().font(.body.weight(.semibold))
                }
                if !folder.retryTargets.isEmpty {
                    Button("补齐离线文件…", action: fill).controlSize(.small).disabled(busy || scanning)
                }
                Text(!scanning && !folder.finished ? "未完成检查" : folder.statusLabel).foregroundStyle(folder.isReady ? Workbench.verified : Workbench.stone).font(.callout)
            }
            if let until = folder.keepUntil {
                Text("离线保留至 " + until.addingTimeInterval(-1).formatted(date: .abbreviated, time: .omitted))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if folder.files > 0 { ProgressView(value: Double(folder.ready), total: Double(folder.files)).accessibilityLabel("文件就绪进度") }
            Text("\(folder.ready) / \(folder.files) 个\(folder.finished && folder.unreadDirectories == 0 ? "" : "已发现")文件就绪")
                .font(.callout).monospacedDigit()
            Text(folder.byteSummary).font(Workbench.note).monospacedDigit().foregroundStyle(.secondary)
                .help("按完整文件计算。下载中的文件在访达保留完成后计入就绪大小。")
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
                                if detail.canRetry { Button("请求下载") { action(detail.target, true) } }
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
