import SwiftUI

@MainActor private final class IssueViewState: ObservableObject {
    @Published var query = ""
    @Published var selection = Set<String>()
    @Published var showingCleared = false
    @Published var historySelection: String?
    @Published var comparison: SyncIssue?
}

@MainActor struct SyncIssuesPane: View {
    @ObservedObject var workspace: WorkspaceModel
    let isConfigured: Bool
    let openConnection: () -> Void
    @StateObject private var local = IssueViewState()

    private var filtered: [SyncIssue] {
        workspace.syncIssues.filter { matches([$0.name, $0.reason, $0.sourceTitle, $0.operationTitle]) }
    }

    private var history: [ClearedSyncIssue] {
        workspace.clearedSyncIssues.filter { matches([$0.name, $0.reason, $0.sourceTitle, $0.operationTitle]) }
    }

    private var selected: SyncIssue? {
        guard local.selection.count == 1, let id = local.selection.first else { return nil }
        return filtered.first { $0.id == id }
    }

    private func matches(_ fields: [String]) -> Bool {
        let term = local.query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty || fields.contains { $0.localizedStandardContains(term) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if local.showingCleared { clearedList }
            else { activeList }
            if !workspace.issueActionMessage.isEmpty && !local.showingCleared {
                Divider()
                Label(workspace.issueActionMessage, systemImage: "info.circle")
                    .font(.callout).textSelection(.enabled)
                    .padding(.horizontal, 16).padding(.vertical, 8)
            }
        }
        .mochiFeedback(local.showingCleared)
        .sheet(item: $local.comparison) { ConflictComparisonSheet(issue: $0, workspace: workspace) }
        .task(id: isConfigured) { if isConfigured { workspace.refreshFinderActivity() } }
        .onChange(of: filtered.map(\.id), initial: true) { _, ids in
            local.selection.formIntersection(ids)
            if let focus = workspace.selectedIssueID, local.selection.isEmpty, ids.contains(focus) { local.selection = [focus] }
            else if local.selection.isEmpty, local.query.isEmpty, let first = ids.first { local.selection = [first] }
        }
        .onChange(of: local.selection) { old, new in
            if new.count == 1, let id = new.first, old != new { workspace.selectedIssueID = id }
        }
        .onChange(of: workspace.selectedIssueID) { _, new in
            guard let new, workspace.syncIssues.contains(where: { $0.id == new }) else { return }
            if !local.selection.contains(new) || local.showingCleared {
                local.showingCleared = false
                if !filtered.contains(where: { $0.id == new }) { local.query = "" }
                local.selection = [new]
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if local.showingCleared {
                Button { toggleHistory() } label: { Label("返回", systemImage: "chevron.left") }
                    .mochiSecondaryControl().help("返回待处理问题")
                Text("已清除").font(.callout.weight(.semibold))
            } else {
                Text("\(workspace.syncIssues.count) 项待处理").font(.callout.weight(.semibold)).monospacedDigit()
            }
            Spacer(minLength: 3)
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("筛选问题", text: $local.query).textFieldStyle(.plain)
                    .accessibilityLabel("按名称、来源或原因筛选同步问题")
            }
            .padding(.horizontal, 9).frame(minWidth: 95, maxWidth: 160, minHeight: 26)
            .background(.quaternary.opacity(0.6), in: Capsule())

            if !local.showingCleared {
                MochiGlassControls {
                    HStack(spacing: 7) {
                        Button("全选") { local.selection = Set(filtered.map(\.id)) }
                            .mochiSecondaryControl().disabled(filtered.isEmpty).help("选择当前筛选结果")
                        Button(local.selection.count > 1 ? "清除 \(local.selection.count) 项" : "清除") { clear(local.selection) }
                            .disabled(local.selection.isEmpty).help("从待处理列表清除所选记录")
                        Menu {
                            Button("查看已清除记录", systemImage: "clock.arrow.circlepath") { toggleHistory() }
                            Divider()
                            Button("刷新同步问题", systemImage: "arrow.clockwise") { workspace.refreshFinderActivity() }
                                .disabled(!isConfigured)
                        } label: {
                            Image(systemName: "ellipsis").frame(width: 23, height: 24)
                                .mochiGlassSurface(interactive: true)
                        }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .help("同步问题操作").accessibilityLabel("同步问题操作")
                    }
                }
            }
        }
        .mochiListToolbar()
    }

    @ViewBuilder private var activeList: some View {
        if filtered.isEmpty {
            emptyState.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(filtered, selection: $local.selection) { issue in
                issueRow(title: issue.name, subtitle: issue.sourceTitle + " · " + issue.operationTitle, date: issue.date, icon: icon(issue))
                    .tag(issue.id)
            }.listStyle(.inset)
                .contextMenu(forSelectionType: String.self) { ids in
                    if ids.count == 1, let id = ids.first, let issue = filtered.first(where: { $0.id == id }) {
                        commands(issue)
                        Divider()
                    }
                    if !ids.isEmpty {
                        Button(ids.count == 1 ? "清除" : "清除 \(ids.count) 项") { clear(ids) }
                    }
                }
                .onDeleteCommand { clear(local.selection) }
            if let selected {
                Divider()
                inspector(selected).id(selected.id).transition(.opacity)
            } else if local.selection.count > 1 {
                Divider()
                Text("已选中 \(local.selection.count) 项").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 18).padding(.vertical, 11)
            }
        }
    }

    @ViewBuilder private var clearedList: some View {
        if history.isEmpty {
            WorkspacePlaceholder(symbol: "clock.arrow.circlepath",
                                 title: local.query.isEmpty ? "暂无已清除的记录" : "没有匹配的记录",
                                 detail: "") { EmptyView() }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(history, selection: $local.historySelection) { issue in
                issueRow(title: issue.name, subtitle: issue.sourceTitle + " · " + issue.operationTitle,
                         date: issue.clearedAt ?? issue.date, icon: "clock")
                    .tag(issue.id)
            }.listStyle(.inset)
                .onChange(of: history.map(\.id), initial: true) { _, ids in
                    if let current = local.historySelection, ids.contains(current) { return }
                    local.historySelection = ids.first
                }
            if let item = history.first(where: { $0.id == local.historySelection }) {
                Divider()
                VStack(alignment: .leading, spacing: 7) {
                    Label(item.name, systemImage: "clock").font(.headline).textSelection(.enabled)
                    reasonText(item.reason)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 18).padding(.vertical, 13).background(Workbench.inset)
            }
        }
    }

    private func issueRow(title: String, subtitle: String, date: Date, icon: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 20)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 6)
            Text(date.formatted(date: .abbreviated, time: .shortened)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4).contentShape(Rectangle())
        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
    }

    @ViewBuilder private var emptyState: some View {
        if !local.query.isEmpty && !workspace.syncIssues.isEmpty {
            WorkspacePlaceholder(symbol: "magnifyingglass", title: "没有匹配的问题", detail: "") {
                Button("清除筛选") { local.query = "" }.controlSize(.small)
            }
        } else if isConfigured {
            WorkspacePlaceholder(symbol: "checkmark.circle", title: "暂无待处理的同步问题", detail: "",
                                 isSuccess: true) { EmptyView() }
        } else {
            WorkspacePlaceholder(symbol: "link", title: "尚未连接云盘", detail: "连接云盘后，可以在这里查看同步失败原因和冲突副本。") {
                Button("连接管理", action: openConnection)
            }
        }
    }

    @ViewBuilder private func reasonText(_ reason: String) -> some View {
        if reason.count > 235 || reason.split(separator: "\n").count > 3 {
            ScrollView {
                Text(reason).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 88, alignment: .topLeading).font(.callout).textSelection(.enabled)
        } else {
            Text(reason).fixedSize(horizontal: false, vertical: true).font(.callout).textSelection(.enabled)
        }
    }

    private func inspector(_ issue: SyncIssue) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(issue.name, systemImage: icon(issue)).font(.headline)
                .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            reasonText(issue.reason)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { commands(issue) }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 6) { commands(issue) }
            }.controlSize(.small).padding(.top, 3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18).padding(.vertical, 13).background(Workbench.inset)
    }

    @ViewBuilder private func commands(_ issue: SyncIssue) -> some View {
        if issue.canOpenConflict {
            Button("比较版本", systemImage: "rectangle.split.2x1") { local.comparison = issue }
            Button("在访达显示冲突副本") { workspace.openConflict(issue) }
        }
        if issue.canRetry { Button("重试") { workspace.retryIssue(issue) } }
        if issue.isAuthorization { Button("管理连接", action: openConnection) }
        if issue.canReveal { Button("在访达中显示") { workspace.revealIssue(issue) } }
        Button("复制诊断") { workspace.copyIssueDiagnostic(issue) }.help("复制已脱敏的问题摘要")
    }

    private func clear(_ ids: Set<String>) {
        let keys = Set(filtered.filter { ids.contains($0.id) }.map(\.eventKey))
        workspace.clearIssues(keys)
        local.selection.subtract(ids)
    }

    private func toggleHistory() {
        local.query = ""
        workspace.clearIssueActionMessage()
        local.showingCleared.toggle()
    }

    private func icon(_ issue: SyncIssue) -> String {
        if issue.canOpenConflict { return "doc.on.doc" }
        return issue.isAuthorization ? "key" : "exclamationmark.circle"
    }
}
