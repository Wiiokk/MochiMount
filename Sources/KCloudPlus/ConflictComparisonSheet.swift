import AppKit
import QuickLook
import SwiftUI

@MainActor private final class ComparisonState: ObservableObject {
    @Published var files: [ConflictSide: ConflictFileInfo] = [:]
    @Published var loading = true
    @Published var refreshID = UUID()
    @Published var message = ""
    @Published var request: ComparisonRequest?
    @Published var preview: URL?
    @Published var previewSnapshot: ConflictSnapshot?
}

private struct ComparisonRequest: Identifiable {
    let id = UUID()
    let side: ConflictSide
    let file: DAVEntry
    let saveTo: URL?
}

@MainActor struct ConflictComparisonSheet: View {
    let issue: SyncIssue
    @ObservedObject var workspace: WorkspaceModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var review = ComparisonState()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                FileGlyph(name: issue.name, directory: false, side: 38)
                VStack(alignment: .leading, spacing: 4) {
                    Text(tr("比较冲突版本")).font(.title2.weight(.semibold)).foregroundStyle(Workbench.ink)
                        .accessibilityAddTraits(.isHeader)
                    Text(issue.name).font(.callout).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(issue.name)
                }
                Spacer()
                Button { review.refreshID = UUID() } label: { Image(systemName: "arrow.clockwise") }
                    .mochiSecondaryControl().help(tr("重新读取两份文件的云端信息"))
                    .accessibilityLabel(tr("刷新版本信息")).disabled(review.loading || review.request != nil)
            }
            ScrollView {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(ConflictSide.allCases) { side in card(side) }
                }.padding(2)
            }
            if review.loading || review.request != nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(review.loading ? tr("正在读取云端文件信息…") : tr("正在读取所选版本…"))
                    if review.request != nil { Button(tr("取消")) { review.request = nil }.controlSize(.small) }
                }.font(.callout)
            } else if !review.message.isEmpty {
                Label(review.message, systemImage: "info.circle").font(.callout).textSelection(.enabled)
            }
            VStack(alignment: .leading, spacing: 10) {
                Divider()
                Text(tr("比较的是当前云端文件。另存会创建新文件。"))
                    .font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Spacer()
                    Button(tr("关闭")) { dismiss() }.keyboardShortcut(.cancelAction).mochiSecondaryControl()
                    Button(tr("保留两份并清除记录")) {
                        workspace.clearIssues([issue.eventKey])
                        if workspace.syncIssues.contains(where: { $0.eventKey == issue.eventKey }) {
                            review.message = workspace.issueActionMessage
                        } else { dismiss() }
                    }.keyboardShortcut(.defaultAction).buttonStyle(MochiButtonStyle())
                        .disabled(review.loading || review.request != nil || !ConflictSide.allCases.allSatisfy { review.files[$0]?.entry != nil })
                }
            }
        }
        .padding(20)
        .frame(minWidth: 410, idealWidth: 610, maxWidth: 700, minHeight: 330, idealHeight: 350, maxHeight: 620)
        .background(Workbench.background)
        .task(id: review.refreshID) { await load() }
        .task(id: review.request?.id) { if let request = review.request { await perform(request) } }
        .quickLookPreview($review.preview)
        .onChange(of: review.preview) { _, new in if new == nil { review.previewSnapshot = nil } }
        .onChange(of: workspace.syncIssues) { _, issues in
            if !issues.contains(where: { $0.eventKey == issue.eventKey }) { dismiss() }
        }
        .onDisappear { review.preview = nil; review.previewSnapshot = nil }
    }

    private func card(_ side: ConflictSide) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            Label(side.title, systemImage: side.symbol)
                .font(.headline).foregroundStyle(Workbench.ink).accessibilityAddTraits(.isHeader)
            Divider()
            if let file = review.files[side]?.entry {
                HStack(alignment: .center, spacing: 7) {
                    FileGlyph(name: file.name, directory: false, side: 25)
                    Text(file.name).fontWeight(.medium).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                }
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 5) {
                    GridRow { Text(tr("大小")); Text(WorkspaceFormat.bytes(file.size)).monospacedDigit() }
                    GridRow {
                        Text(tr("修改"))
                        Text(file.modifiedAt?.formatted(date: .abbreviated, time: .shortened) ?? "—")
                            .help(file.modifiedAt?.formatted(date: .complete, time: .standard) ?? "—")
                    }
                }.font(.caption).foregroundStyle(.secondary)
                if ConflictSnapshot.sameRevision(file, file) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { fileActions(file, side: side) }
                        VStack(alignment: .leading, spacing: 6) { fileActions(file, side: side) }
                    }.controlSize(.small).mochiSecondaryControl().disabled(review.request != nil || review.loading)
                } else {
                    Text(tr("123 未提供可核对的版本信息，请在访达中查看。")).font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text(review.files[side]?.message ?? tr("正在读取…")).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(minHeight: 132, alignment: .topLeading)
        .padding(14).mochiPaper()
    }

    @ViewBuilder private func fileActions(_ file: DAVEntry, side: ConflictSide) -> some View {
        Button(tr("预览"), systemImage: "eye") {
            review.request = ComparisonRequest(side: side, file: file, saveTo: nil)
        }.help(tr("从 123 云盘读取并用快速查看预览"))
        Button(tr("另存…")) { chooseDestination(for: file, side: side) }
            .help(tr("另存此版本")).accessibilityLabel(tr("另存") + side.title)
    }

    private func load() async {
        review.loading = true
        review.files = [:]
        review.message = ""
        defer { if !Task.isCancelled { review.loading = false } }
        do {
            let credentials = try workspace.conflictCredentials(for: issue)
            let locations = try await currentLocations(credentials)
            async let original = ConflictFileInfo.inspect(locations.original, using: credentials)
            async let copy = ConflictFileInfo.inspect(locations.copy, using: credentials)
            let pair = await (original, copy)
            try Task.checkCancellation()
            try validateAccount(credentials)
            review.files = [.original: pair.0, .copy: pair.1]
        } catch {
            guard !Task.isCancelled else { return }
            for side in ConflictSide.allCases { review.files[side] = ConflictFileInfo(entry: nil, message: error.localizedDescription) }
        }
    }

    private func currentLocations(_ credentials: DAVAccessCredentials) async throws -> ConflictLocations {
        guard let id = issue.jobID else { throw CloudFailure(tr("这条记录缺少文件标识。")) }
        let result = try await NativeProviderHost.conflictLocations(account: credentials.connectionID, id: id)
        try Task.checkCancellation()
        try validateAccount(credentials)
        return result
    }

    private func validateAccount(_ credentials: DAVAccessCredentials) throws {
        let live = try workspace.conflictCredentials(for: issue)
        guard credentials.connectionID == live.connectionID, credentials.endpoint == live.endpoint else {
            throw CloudFailure(tr("云盘连接已经变化，请重新打开比较窗口。"))
        }
    }

    private func chooseDestination(for file: DAVEntry, side: ConflictSide) {
        let panel = NSSavePanel()
        panel.title = tr("另存\(side.title)")
        let name = (review.files[.original]?.entry?.name ?? file.name) as NSString
        let suffix = name.pathExtension
        panel.nameFieldStringValue = name.deletingPathExtension + tr("（选用版本）") + (suffix.isEmpty ? "" : "." + suffix)
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard !FileManager.default.fileExists(atPath: url.path) else {
            review.message = tr("请选择一个新文件名，目标位置已有同名文件。")
            return
        }
        review.request = ComparisonRequest(side: side, file: file, saveTo: url)
    }

    private func perform(_ job: ComparisonRequest) async {
        review.message = ""
        defer { if review.request?.id == job.id { review.request = nil } }
        do {
            let credentials = try workspace.conflictCredentials(for: issue)
            guard try await job.side.url(in: currentLocations(credentials)) == job.file.url else { throw FileCacheError.remoteChanged }
            let snapshot = try await ConflictSnapshot.read(job.file, using: credentials)
            guard try await job.side.url(in: currentLocations(credentials)) == job.file.url else { throw FileCacheError.remoteChanged }
            if let target = job.saveTo {
                try await snapshot.saveNewFile(at: target) {
                    try await MainActor.run { try validateAccount(credentials) }
                }
                review.message = tr("已另存到 \(target.path)")
            } else {
                review.previewSnapshot = snapshot
                review.preview = snapshot.file
            }
        } catch {
            if !Task.isCancelled { review.message = error.localizedDescription }
        }
    }
}
