import SwiftUI

/// Kept outside the file list so clearing its rows cannot clear a queue warning.
@MainActor struct FinderQueueSummary: View {
    @ObservedObject var workspace: WorkspaceModel
    let openConnection: () -> Void
    let openProtection: () -> Void

    var body: some View {
        let warning = workspace.queueNeedsAttention
        let tint = warning ? Workbench.warning : workspace.queueClear ? Workbench.verified : Workbench.stone
        let symbol = warning ? "exclamationmark.triangle.fill" :
            workspace.queueClear ? "checkmark.circle.fill" : "arrow.triangle.2.circlepath"
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 11) {
                Image(systemName: symbol).font(.system(size: 16, weight: .medium))
                    .foregroundStyle(tint).frame(width: 32, height: 32)
                    .background(tint.opacity(0.10), in: Circle())
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 9) {
                        Text(workspace.queueSummary).font(Workbench.label).foregroundStyle(Workbench.ink)
                        if let check = workspace.finderQueue.report {
                            Text(check.checkedAt, format: .dateTime.hour().minute().second())
                                .font(Workbench.meta.monospacedDigit()).foregroundStyle(Workbench.stone)
                                .help(tr("上次成功读取队列的时间"))
                        }
                    }
                    Text(workspace.queueDetail).font(Workbench.note).foregroundStyle(Workbench.stone)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }.layoutPriority(1)
                Spacer(minLength: 3)
                if workspace.canRetryRecordSave {
                    Button(tr("重试保存")) { workspace.retryRecordSave() }
                } else if !workspace.persistenceProblem.isEmpty {
                    Button(tr("重试保存")) { workspace.attemptSave() }
                } else if workspace.queueUnavailable != nil && !workspace.finderStatusStale {
                    Button(tr("连接管理"), action: openConnection)
                }
                Button { workspace.recheckFinderQueue() } label: {
                    Label(workspace.checkingFinderQueue ? tr("检查中") : tr("重新检查"), systemImage: "arrow.clockwise")
                        .frame(minWidth: 70)
                }
                .disabled(workspace.checkingFinderQueue || !workspace.finderQueueEnabled)
                .help(tr("重新读取访达队列，核对有凭据的目录关联。不重传、覆盖或删除文件。"))
            }
            if workspace.safetyReason != nil || workspace.heldDirectoryChildren != nil {
                HStack(spacing: 8) {
                    let message = workspace.heldDirectoryChildren.map {
                        tr("已拦截一个含 \($0) 个直接子项的文件夹删除操作，其他写入不受影响。")
                    } ?? tr("访达写入已暂停，需手动复核。")
                    Label(message, systemImage: "lock.shield")
                        .font(Workbench.note).foregroundStyle(Workbench.warning)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(tr("查看保护记录"), action: openProtection)
                }.padding(.leading, 43)
            }
        }
        .mochiSecondaryControl().controlSize(.small)
        .padding(.horizontal, 16).padding(.vertical, 13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Workbench.inset)
    }
}
