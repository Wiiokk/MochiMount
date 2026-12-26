import SwiftUI

struct FolderUpdateReview: View {
    let row: DropReviewItem
    @ObservedObject var session: DropPreflightPresenter

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(tr("更新“") + (row.existingFolderName ?? row.name) + "”").font(.headline)
            if let update = row.update {
                Text(summary(update)).font(Workbench.note).foregroundStyle(Workbench.stone)
                let pending = update.entries.filter { $0.canVerify && $0.remoteProof == nil }
                if !pending.isEmpty {
                    let volume = pending.reduce(Int64(0)) { partial, entry in
                        let sum = partial.addingReportingOverflow(max(0, entry.remote?.size ?? 0))
                        return sum.overflow ? Int64.max : sum.partialValue
                    }
                    Text(tr("核对全部待确认文件需下载") + (pending.contains { $0.remote?.size == nil } ? tr("至少 ") : tr("约 ")) + WorkspaceFormat.bytes(volume) + tr("。仅云端项目会保留，替换与增强校验会额外回读。"))
                        .font(Workbench.note).foregroundStyle(Workbench.stone)
                }
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(update.entries) { entry in
                            HStack(alignment: .top, spacing: 8) {
                                Toggle(tr("投递 ") + entry.path, isOn: Binding(get: { entry.selected }, set: {
                                    session.selectDifference(entry.path, selected: $0)
                                })).toggleStyle(.checkbox).labelsHidden()
                                    .accessibilityLabel(tr("投递 ") + entry.path)
                                    .disabled(!entry.canSelect || session.comparisonBusy)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(entry.path).lineLimit(2).truncationMode(.middle).help(entry.path)
                                    Text(MochiLanguage.label(entry.kind.rawValue) + tr(" · ") + entry.explanation)
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if entry.canVerify && entry.remoteProof == nil {
                                    Button(tr("核对内容")) { session.verifyDifference(entry.path) }
                                        .controlSize(.small).disabled(session.comparisonBusy)
                                        .help(tr("读取这一个云端文件，计算并比较 SHA-256"))
                                }
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if session.comparisonBusy {
                HStack { ProgressView().controlSize(.small); Text(session.detail).font(.caption) }
            }
            if let error = session.comparisonError { Text(error).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            if row.update == nil { Spacer() }
        }
        .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func summary(_ update: FolderUpdate) -> String {
        let counts = Dictionary(grouping: update.entries, by: \.kind)
        return FolderUpdate.Kind.allCases.map { MochiLanguage.label($0.rawValue) + " " + String(counts[$0]?.count ?? 0) }.joined(separator: tr(" · "))
    }
}
