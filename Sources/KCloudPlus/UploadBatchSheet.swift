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
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Text(tr("上传批次")).font(.title2.weight(.semibold)).foregroundStyle(Workbench.ink)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 12)
                Button(tr("完成")) { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(MochiButtonStyle())
            }
            if let batch = current {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .top, spacing: 12) {
                        FileGlyph(name: batch.targetName, directory: true, side: 38)
                        VStack(alignment: .leading, spacing: 4) {
                            Picker(tr("批次"), selection: $selection) {
                                ForEach(workspace.uploadBatches) { batch in
                                    Text(batch.targetName + tr(" · ") + batch.began.formatted(date: .abbreviated, time: .shortened))
                                        .lineLimit(1).truncationMode(.middle).tag(batch.id)
                                }
                            }
                            .labelsHidden().pickerStyle(.menu).controlSize(.regular)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Text(batch.summary).font(.callout.monospacedDigit()).foregroundStyle(Workbench.ink)
                                .fixedSize(horizontal: false, vertical: true)
                            if batch.origin == .finder {
                                Text(tr("访达项目按目标目录和相近时间汇总，计数随系统上报更新。"))
                                    .font(Workbench.note).foregroundStyle(Workbench.stone)
                            }
                        }
                    }
                    .padding(14)
                    if batch.pendingCount > 0 || workspace.batchAlerts.rule(workspace.batchAccount, batch.id) != nil {
                        BatchAlertControls(alerts: workspace.batchAlerts, batch: batch, account: workspace.batchAccount)
                    }
                    Divider()
                    HStack(spacing: 12) {
                        Picker(tr("筛选批次项目"), selection: $attentionOnly) {
                            Text(tr("全部项目")).tag(false)
                            Text(tr("待处理")).tag(true)
                        }.labelsHidden().mochiAdaptivePicker()
                        Spacer(minLength: 8)
                        if batch.origin == .finder {
                            Button(tr("更新记录")) { workspace.refreshFinderActivity() }
                                .mochiSecondaryControl().help(tr("根据访达上报的任务重新核对批次"))
                        }
                        if !workspace.retryableUploadBatchIssues(batch).isEmpty {
                            Button(tr("重试可处理项")) { workspace.retryUploadBatch(batch.id) }.mochiSecondaryControl()
                        }
                    }
                    .controlSize(.small).padding(.horizontal, 14).padding(.vertical, 10)
                    Divider()
                    let visible = attentionOnly ? batch.items.filter { $0.result.needsAttention } : batch.items
                    if visible.isEmpty {
                        Text(tr("这一批没有待处理的项目。"))
                            .frame(maxWidth: .infinity, maxHeight: .infinity).foregroundStyle(.secondary)
                    } else {
                        List(visible) { item in
                            HStack(spacing: 10) {
                                FileGlyph(name: item.name, directory: item.folderID != nil, side: 26)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.name).font(Workbench.label).lineLimit(1)
                                        .truncationMode(.middle).help(item.name)
                                    if !item.detail.isEmpty {
                                        Text(item.detail).font(Workbench.note).foregroundStyle(Workbench.stone)
                                            .lineLimit(2).help(item.detail)
                                    }
                                }
                                Spacer(minLength: 8)
                                Text(item.statusTitle).font(Workbench.note).fixedSize()
                                    .foregroundStyle(item.result.needsAttention ? Workbench.warning :
                                        (item.result == .verified ? Workbench.verified : Workbench.stone))
                                if workspace.jobs.contains(where: { $0.id == item.id }) {
                                    Button {
                                        dismiss()
                                        workspace.requestedTransferID = item.id
                                    } label: { Image(systemName: "chevron.right") }
                                    .controlSize(.small).mochiSecondaryControl()
                                    .help(tr("查看传输详情")).accessibilityLabel(tr("查看 \(item.name) 的详情"))
                                }
                            }
                            .frame(minHeight: 40).padding(.vertical, 3)
                            .listRowBackground(Color.clear)
                        }
                        .listStyle(.plain).scrollContentBackground(.hidden)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .mochiPaper()
            } else {
                Text(tr("暂无上传批次")).frame(maxWidth: .infinity, maxHeight: .infinity)
                    .foregroundStyle(.secondary).mochiPaper()
            }
        }
        .padding(20)
        .frame(minWidth: 490, idealWidth: 560, maxWidth: 600, minHeight: 330, idealHeight: 450, maxHeight: 600)
        .background(Workbench.background)
        .onChange(of: selection) { _, _ in attentionOnly = (current?.needsAttentionCount ?? 0) > 0 }
    }
}
