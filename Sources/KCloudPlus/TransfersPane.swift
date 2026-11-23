import SwiftUI

private enum TransferFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case active = "进行中"
    case finished = "已完成"
    case attention = "失败或取消"
    var id: Self { self }

    func includes(_ item: CloudTransferItem) -> Bool {
        switch self {
        case .all: true
        case .active: item.state == .queued || item.state == .running
        case .finished: item.state == .succeeded
        case .attention: item.state == .failed || item.state == .cancelled
        }
    }
}

@MainActor
private final class QueueViewState: ObservableObject {
    @Published var filter: TransferFilter = .all
    @Published var renaming: CloudTransferItem?
    @Published var newName = ""
}

@MainActor
struct TransfersPane: View {
    @ObservedObject var workspace: WorkspaceModel
    let readOnly: Bool
    let showFiles: () -> Void
    @StateObject private var local = QueueViewState()

    private var visibleItems: [CloudTransferItem] { workspace.jobs.filter(local.filter.includes) }

    var body: some View {
        let items = visibleItems
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Picker("筛选传输", selection: $local.filter) {
                    ForEach(TransferFilter.allCases) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                Button(action: showFiles) { Label("选择上传位置", systemImage: "folder") }
                    .help("在应用文件浏览器中选择上传目录")
            }.padding(.horizontal, 15).padding(.vertical, 9).background(.bar)
            Divider()
            if items.isEmpty {
                WorkspacePlaceholder(symbol: workspace.jobs.isEmpty ? "arrow.up.arrow.down" : "line.3.horizontal.decrease",
                                     title: workspace.jobs.isEmpty ? "还没有传输记录" : "没有符合筛选条件的传输",
                                     detail: workspace.jobs.isEmpty ? "将文件拖入访达中的“123云盘”，即可在这里查看上传进度。" : "") { EmptyView() }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(items) { item in
                    TransferRow(item: item, readOnly: readOnly, cancel: { workspace.cancel(item.id) },
                                retry: { workspace.retry(item.id) },
                                renameAndRetry: { local.newName = item.name; local.renaming = item })
                }.listStyle(.inset)
            }
            Divider()
            HStack(spacing: 7) {
                Text("\(workspace.activeUploadCount) 项传输中")
                Text("·")
                Text("\(workspace.jobs.filter { $0.state == .queued }.count) 项等待")
                Spacer()
                Text("\(workspace.jobs.count) 条记录")
            }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .padding(.horizontal, 14).padding(.vertical, 7)
        }
        .sheet(item: $local.renaming) { item in
            VStack(alignment: .leading, spacing: 15) {
                Text("更名后重新上传").font(.title3.weight(.semibold))
                Text("请输入新的云端文件名，已有文件会保留。").font(.callout).foregroundStyle(.secondary)
                TextField("云端文件名", text: $local.newName).textFieldStyle(.roundedBorder)
                HStack {
                    Spacer()
                    Button("取消") { local.renaming = nil }.keyboardShortcut(.cancelAction)
                    Button("重新上传") {
                        local.renaming = nil
                        workspace.retry(item.id, as: local.newName)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(readOnly || local.newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.padding(22).frame(width: 360)
        }
    }


}

private struct TransferRow: View {
    let item: CloudTransferItem
    let readOnly: Bool
    let cancel: () -> Void
    let retry: () -> Void
    let renameAndRetry: () -> Void

    private var title: String {
        switch item.state {
        case .queued: "等待上传"
        case .running: progress == 1 ? "等待服务端确认" : "正在上传"
        case .succeeded: item.isFinder && item.bytesDone == 0 ? "0 字节写入" : "已完成"
        case .failed: "上传失败"
        case .cancelled: "已取消"
        }
    }

    private var tint: Color {
        switch item.state {
        case .queued, .cancelled: .secondary
        case .running: .blue
        case .succeeded: .teal
        case .failed: .red
        }
    }

    private var progress: Double? {
        guard let total = item.totalBytes, total > 0 else { return nil }
        return min(1, max(0, Double(item.bytesDone) / Double(total)))
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            FileGlyph(name: item.name, directory: false, side: 29)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Text(item.name).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle).help(item.name)
                    Spacer()
                    Text(title).font(.caption.weight(.medium)).foregroundStyle(tint)
                }
                if item.state == .running || item.state == .queued {
                    if let progress {
                        ProgressView(value: progress).progressViewStyle(.linear)
                            .accessibilityLabel("上传进度")
                    } else if item.state == .running {
                        ProgressView().progressViewStyle(.linear).accessibilityLabel("正在上传")
                    }
                }
                HStack(spacing: 6) {
                    Text(item.isFinder ? "访达" : "MochiMount")
                    Text("·")
                    Text(item.totalBytes == nil ? WorkspaceFormat.bytes(item.bytesDone) : "\(WorkspaceFormat.bytes(item.bytesDone)) / \(WorkspaceFormat.bytes(item.totalBytes))")
                    if let progress, item.state == .running {
                        Text("·")
                        Text(progress.formatted(.percent.precision(.fractionLength(0))))
                    }
                }
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                if item.isFinder && item.state == .failed {
                    Text("请在发起操作的应用或访达中重新上传。").font(.caption).foregroundStyle(.secondary)
                }
                if !item.message.isEmpty {
                    Text(item.message).font(.callout)
                        .foregroundStyle(item.state == .failed ? Color.red : .secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !item.isFinder && (item.state == .running || item.state == .queued) {
                Button("取消", action: cancel).controlSize(.small)
                    .accessibilityLabel("取消上传 \(item.name)")
            } else if !item.isFinder && (item.state == .failed || item.state == .cancelled) {
                Menu {
                    Button("按原名重试", action: retry)
                    Button("更名后重试…", action: renameAndRetry)
                } label: { Text("重试") } primaryAction: { retry() }
                .fixedSize().controlSize(.small)
                .accessibilityLabel("重试上传 \(item.name)")
                .disabled(readOnly)
                .help(readOnly ? "关闭只读模式后可重试上传。" : "按原名重试，或使用新文件名。")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
    }
}
