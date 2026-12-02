import SwiftUI

@MainActor
struct UploadBatchSheet: View {
    @ObservedObject var workspace: WorkspaceModel
    @ViewState private var selection: UUID
    @ViewState private var attentionOnly: Bool
    @Environment(\.dismiss) private var dismiss

    init(workspace: WorkspaceModel, batch: UploadBatch) {
        self.workspace = workspace
        _selection = ViewState(wrappedValue: batch.id)
        _attentionOnly = ViewState(wrappedValue: batch.needsAttentionCount > 0)
    }

    private var current: UploadBatch? { workspace.uploadBatches.first { $0.id == selection } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("上传批次").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Picker("批次", selection: $selection) {
                ForEach(workspace.uploadBatches) { batch in
                    Text(batch.targetName + " · " + batch.began.formatted(date: .abbreviated, time: .shortened))
                        .tag(batch.id)
                }
            }
            if let batch = current {
                Text(batch.summary).font(.callout.weight(.medium)).monospacedDigit()
                if batch.origin == .finder {
                    Text("访达项目按目标目录和相近时间汇总，计数随系统上报更新。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Picker("筛选批次项目", selection: $attentionOnly) {
                        Text("全部项目").tag(false)
                        Text("待处理").tag(true)
                    }.labelsHidden().pickerStyle(.segmented)
                    Spacer()
                    Button("重试可处理项") { workspace.retryUploadBatch(batch.id) }
                        .disabled(workspace.retryableUploadBatchIssues(batch).isEmpty)
                }
                let visible = attentionOnly ? batch.items.filter { $0.result.needsAttention } : batch.items
                if visible.isEmpty {
                    Text("这一批没有待处理的项目。")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .foregroundStyle(.secondary)
                } else {
                    List(visible) { item in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                                if !item.detail.isEmpty {
                                    Text(item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                            Spacer()
                            Text(item.result.title).font(.caption)
                                .foregroundStyle(item.result == .verified ? Workbench.verified : Color.secondary)
                            if workspace.jobs.contains(where: { $0.id == item.id }) {
                                Button {
                                    dismiss()
                                    workspace.requestedTransferID = item.id
                                } label: { Image(systemName: "chevron.right") }
                                .mochiSecondaryControl().help("查看传输详情").accessibilityLabel("查看 \(item.name) 的详情")
                            }
                        }.padding(.vertical, 3)
                    }.listStyle(.inset)
                }
            } else {
                Text("暂无上传批次").frame(maxWidth: .infinity, maxHeight: .infinity)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .frame(width: 610, height: 448)
        .buttonStyle(MochiButtonStyle())
        .onChange(of: selection) { _, _ in attentionOnly = (current?.needsAttentionCount ?? 0) > 0 }
    }
}
