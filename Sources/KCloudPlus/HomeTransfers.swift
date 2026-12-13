import SwiftUI

/// Jobs arrive in queue order with active work first. Keep it in the list so progress,
/// warnings and receipts can be visible together without moving the other sections.
@MainActor
struct HomeTransfers: View {
    @ObservedObject var workspace: WorkspaceModel
    let compact: Bool
    let openTransfer: (UUID) -> Void
    let openTransfers: () -> Void

    var body: some View {
        let visible = workspace.jobs.prefix(5)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text("最近传输")
                    .font(.system(size: 16, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                let running = workspace.activeTransferCount
                let waiting = workspace.jobs.lazy.filter { $0.state == .queued }.count
                if running > 0 || waiting > 0 {
                    Text([running > 0 ? "\(running) 项进行中" : nil, waiting > 0 ? "\(waiting) 项等待" : nil]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(Workbench.note.monospacedDigit()).foregroundStyle(Workbench.stone)
                }
                Spacer()
                Button(action: openTransfers) {
                    HStack(spacing: 4) {
                        Text("全部传输")
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                    }.font(Workbench.note.weight(.medium))
                        .frame(minHeight: 28).contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(Workbench.accent)
                .help("打开传输队列")
            }.padding(.bottom, 7)
            if visible.isEmpty {
                VStack(spacing: 7) {
                    Image(systemName: "tray").font(.system(size: 24, weight: .light))
                        .foregroundStyle(Workbench.accent).accessibilityHidden(true)
                    Text("还没有传输记录").font(Workbench.label)
                    Text("上传和下载的进度、云端回执都会显示在这里。")
                        .font(Workbench.note).foregroundStyle(Workbench.stone)
                }
                .frame(maxWidth: .infinity, minHeight: 125)
                .background(Workbench.inset.opacity(0.6), in: RoundedRectangle(cornerRadius: 14))
            } else {
                ForEach(visible) { job in
                    HomeTransferRow(job: job, activity: TransferPresentation(job: job, status: workspace.uploadStatus(for: job)),
                                    compact: compact, open: { openTransfer(job.id) })
                    if job.id != visible.last?.id {
                        Divider().padding(.leading, 46)
                    }
                }
            }
        }
    }
}

private struct HomeTransferRow: View {
    let job: CloudTransferItem
    let activity: TransferPresentation
    let compact: Bool
    let open: () -> Void
    @ViewState private var hovered = false

    private var timestamp: String {
        if Calendar.current.isDateInToday(job.date) {
            return job.date.formatted(date: .omitted, time: .shortened)
        }
        return WorkspaceFormat.tableDate(job.date)
    }

    private var explanation: String {
        guard let status = activity.evidence else { return job.name + "\n" + activity.title }
        return job.name + "\n" + status.title + " · " + WorkspaceFormat.date(status.date) + "\n" + status.detail
    }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                FileGlyph(name: job.name, directory: job.isFolderTransfer, side: 30)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: job.name).font(Workbench.label).lineLimit(1).truncationMode(.middle)
                    HStack(spacing: 5) {
                        Image(systemName: job.isUpload ? "arrow.up.right" : "arrow.down.left")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(TransferReadout.tint(job)).accessibilityHidden(true)
                        if job.state == .running {
                            Text(job.stage)
                        } else {
                            Text(job.isUpload ? "上传" : "下载")
                            Text("·").accessibilityHidden(true)
                            Text(timestamp)
                            if let size = job.totalBytes, !job.isFolderTransfer, size >= 0 {
                                Text("·").accessibilityHidden(true)
                                Text(WorkspaceFormat.bytes(size))
                            }
                        }
                    }.font(Workbench.meta.monospacedDigit()).foregroundStyle(Workbench.stone).lineLimit(1)
                }.frame(maxWidth: .infinity, alignment: .leading)
                if job.state == .running {
                    TransferMeter(job: job, compact: true).frame(width: compact ? 183 : 230)
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: activity.symbol).accessibilityHidden(true)
                        Text(activity.title).lineLimit(2).multilineTextAlignment(.trailing)
                    }.font(Workbench.note)
                        .foregroundStyle(activity.warning ? Workbench.warning : activity.verified ? Workbench.verified : Workbench.stone)
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutPriority(1)
                }
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Workbench.stone.opacity(hovered ? 1 : 0.60)).accessibilityHidden(true)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, job.state == .running ? 10 : 6)
            .frame(minHeight: compact ? 49 : 54)
            .background(RoundedRectangle(cornerRadius: 10).fill(hovered ? Workbench.sand.opacity(0.48) : .clear)
                .padding(.horizontal, -5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityHint("打开传输详情")
        .help(explanation)
    }
}
