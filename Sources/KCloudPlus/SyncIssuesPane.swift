import SwiftUI

private struct IssueViewState {
    var query = ""
    var selection = Set<String>()
    var showingCleared = false
    var historySelection: String?
    var comparison: SyncIssue?
}

@MainActor struct SyncIssuesPane: View {
    @ObservedObject var workspace: WorkspaceModel
    let isConfigured: Bool
    let openConnection: () -> Void
    let openProtection: () -> Void
    @ViewState private var local = IssueViewState()

    private var filtered: [SyncIssue] {
        workspace.syncIssues.filter { matches([$0.name, $0.reason, $0.sourceTitle, $0.operationTitle]) }
    }

    private struct GroupKey: Hashable {
        let reason: String
        let folder: SyncIssue.FolderAttempt?
        init(_ issue: SyncIssue) { reason = issue.reason; folder = issue.folderAttempt }
    }

    private struct IssueGroup: Identifiable {
        let id: GroupKey
        let items: [SyncIssue]
    }

    private var groups: [IssueGroup] {
        let grouped = Dictionary(grouping: filtered, by: GroupKey.init)
        var seen = Set<GroupKey>()
        return filtered.compactMap { issue in
            let key = GroupKey(issue)
            guard seen.insert(key).inserted, let items = grouped[key] else { return nil }
            return IssueGroup(id: key, items: items)
        }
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
            if isConfigured && !local.showingCleared {
                FinderQueueSummary(workspace: workspace, openConnection: openConnection, openProtection: openProtection)
                Divider().mochiTrayEdge()
            }
            if local.showingCleared || !workspace.syncIssues.isEmpty || !local.query.isEmpty {
                header
                Divider().mochiTrayEdge()
            }
            if local.showingCleared { clearedList }
            else { activeList }
            if !workspace.issueActionMessage.isEmpty && !local.showingCleared {
                Divider().mochiTrayEdge()
                Label(workspace.issueActionMessage, systemImage: "info.circle")
                    .font(.callout).lineLimit(2).help(workspace.issueActionMessage).textSelection(.enabled)
                    .padding(.horizontal, 16).padding(.vertical, 8)
            }
        }
        .mochiCollectionTray()
        .sheet(item: $local.comparison) { ConflictComparisonSheet(issue: $0, workspace: workspace) }
        .task(id: isConfigured) { if isConfigured { workspace.refreshFinderActivity(ifStale: true) } }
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
                Button { toggleHistory() } label: { Label(tr("返回"), systemImage: "chevron.left") }
                    .mochiSecondaryControl().help(tr("返回待处理问题"))
                Text(tr("已清除")).font(.callout.weight(.semibold))
            } else {
                let current = workspace.activeIssueCount
                let past = workspace.syncIssues.count - current
                Text(tr("\(current) 项待核对")).font(.callout.weight(.semibold)).monospacedDigit().fixedSize()
                if past > 0 {
                    Label(tr("\(past) 条历史"), systemImage: "clock").font(Workbench.note.monospacedDigit())
                        .foregroundStyle(Workbench.stone).fixedSize()
                        .help(tr("核对时访达没有对应的待同步操作。旧记录仍可查看，未据此认定上传成功。"))
                }
            }
            Spacer(minLength: 3)
            CollectionSearchField(title: tr("筛选问题"), accessibilityTitle: tr("按名称、来源或原因筛选同步问题"), text: $local.query)
                .frame(minWidth: 95, maxWidth: 160)

            if !local.showingCleared {
                MochiGlassControls {
                    HStack(spacing: 7) {
                        Button(tr("全选")) { local.selection = Set(filtered.map(\.id)) }
                            .mochiSecondaryControl().disabled(filtered.isEmpty).help(tr("选择当前筛选结果"))
                        Button(local.selection.count > 1 ? tr("清除 \(local.selection.count) 项") : tr("清除")) { clear(local.selection) }
                            .disabled(local.selection.isEmpty).help(tr("仅归档提示，不取消同步，也不会更改文件。"))
                        Menu {
                            Button(tr("查看已清除记录"), systemImage: "clock.arrow.circlepath") { toggleHistory() }
                            Divider()
                            Button(tr("刷新同步问题"), systemImage: "arrow.clockwise") { workspace.recheckFinderQueue() }
                                .disabled(!isConfigured)
                        } label: {
                            Image(systemName: "ellipsis").frame(width: 23, height: 24)
                                .mochiGlassSurface(interactive: true)
                        }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .help(tr("同步问题操作")).accessibilityLabel(tr("同步问题操作"))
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
            // A grouped AppKit list can advertise the height of every row to
            // NavigationSplitView. Keep its document inside the remaining space.
            GeometryReader { _ in issueList }
            if let selected {
                Divider().mochiTrayEdge()
                inspector(selected).id(selected.id)
            } else if local.selection.count > 1 {
                Divider().mochiTrayEdge()
                Text(tr("已选中 \(local.selection.count) 项")).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 18).padding(.vertical, 11)
            }
        }
    }

    private var issueList: some View {
        List(selection: $local.selection) {
            ForEach(groups) { section in
                let group = section.items
                if group.count > 1, let first = group.first {
                    Section {
                        ForEach(group) { issue in activeIssue(issue) }
                    } header: {
                        HStack {
                            Text(first.folderAttempt == nil ? first.reason :
                                tr("同一来源的 \(group.count) 个名称 · 写入受保护，未确认创建"))
                                .lineLimit(1).help(first.reason)
                            Spacer()
                            Button(tr("选择同类 \(group.count) 项")) { local.selection = Set(group.map(\.id)) }
                                .buttonStyle(.plain).foregroundStyle(Workbench.accent)
                        }.font(Workbench.note)
                    }
                } else if let issue = group.first { activeIssue(issue) }
            }
        }.listStyle(.inset)
            .scrollContentBackground(.hidden)
            .contextMenu(forSelectionType: String.self) { ids in
                if ids.count == 1, let id = ids.first, let issue = filtered.first(where: { $0.id == id }) {
                    commands(issue)
                    Divider()
                }
                if !ids.isEmpty {
                    Button(ids.count == 1 ? tr("清除") : tr("清除 \(ids.count) 项")) { clear(ids) }
                }
            }
            .onDeleteCommand { clear(local.selection) }
    }

    private func activeIssue(_ issue: SyncIssue) -> some View {
        let subtitle = issue.sourceTitle + tr(" · ") + issue.operationTitle + (issue.isHistorical ? tr(" · 历史记录") : (issue.canRetry ? tr(" · 可重试") : ""))
        return issueRow(title: issue.name, subtitle: subtitle, date: issue.date, icon: icon(issue)).tag(issue.id)
    }

    @ViewBuilder private var clearedList: some View {
        if history.isEmpty {
            WorkspacePlaceholder(symbol: "clock.arrow.circlepath",
                                 title: local.query.isEmpty ? tr("暂无已清除的记录") : tr("没有匹配的记录"),
                                 detail: "") { EmptyView() }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            GeometryReader { _ in
                List(history, selection: $local.historySelection) { issue in
                    issueRow(title: issue.name, subtitle: issue.sourceTitle + tr(" · ") + issue.operationTitle,
                             date: issue.clearedAt ?? issue.date, icon: "clock")
                        .tag(issue.id)
                }.listStyle(.inset)
                    .scrollContentBackground(.hidden)
                    .onChange(of: history.map(\.id), initial: true) { _, ids in
                        if let current = local.historySelection, ids.contains(current) { return }
                        local.historySelection = ids.first
                    }
            }
            if let item = history.first(where: { $0.id == local.historySelection }) {
                Divider().mochiTrayEdge()
                VStack(alignment: .leading, spacing: 7) {
                    Label(item.name, systemImage: "clock").font(.headline).lineLimit(1).truncationMode(.middle).help(item.name).textSelection(.enabled)
                    reasonText(item.reason)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 18).padding(.vertical, 13).background(Workbench.background)
            }
        }
    }

    private func issueRow(title: String, subtitle: String, date: Date, icon: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 20)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                Text(subtitle).font(Workbench.note).foregroundStyle(Workbench.stone).lineLimit(1)
            }
            Spacer(minLength: 6)
            Text(date.formatted(date: .abbreviated, time: .shortened)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4).contentShape(Rectangle())
        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
    }

    @ViewBuilder private var emptyState: some View {
        if !local.query.isEmpty && !workspace.syncIssues.isEmpty {
            WorkspacePlaceholder(symbol: "magnifyingglass", title: tr("没有匹配的问题"), detail: "") {
                Button(tr("清除筛选")) { local.query = "" }.controlSize(.small)
            }
        } else if isConfigured && !workspace.queueClear {
            WorkspacePlaceholder(symbol: "tray", title: tr("没有其他文件问题"),
                                 detail: tr("后台状态见上方。清除记录不会取消待同步项目。")) {
                Button(tr("查看已清除记录")) { toggleHistory() }.mochiSecondaryControl()
            }
        } else if isConfigured {
            WorkspacePlaceholder(symbol: "checkmark.circle", title: tr("暂无待处理的同步问题"), detail: "",
                                 isSuccess: true, animateSuccess: workspace.finderQueue.recoveredAt != nil) {
                Button(tr("查看已清除记录")) { toggleHistory() }.mochiSecondaryControl()
            }
        } else {
            WorkspacePlaceholder(symbol: "link", title: tr("尚未连接云盘"), detail: tr("连接云盘后，可以在这里查看同步失败原因和冲突副本。")) {
                Button(tr("连接管理"), action: openConnection)
            }
        }
    }

    @ViewBuilder private func reasonText(_ reason: String) -> some View {
        if reason.count > 100 || reason.split(separator: "\n", omittingEmptySubsequences: false).count > 3 {
            ScrollView {
                Text(reason).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 66, alignment: .topLeading).font(.callout).textSelection(.enabled)
        } else {
            Text(reason).fixedSize(horizontal: false, vertical: true).font(.callout).textSelection(.enabled)
        }
    }

    private func inspector(_ issue: SyncIssue) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(issue.name, systemImage: icon(issue)).font(.headline)
                .lineLimit(1).truncationMode(.middle).help(issue.name).textSelection(.enabled)
            reasonText(issue.reason)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { commands(issue) }.fixedSize(horizontal: true, vertical: false)
                Menu(tr("处理问题")) { commands(issue) }.fixedSize()
            }.controlSize(.small).padding(.top, 3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18).padding(.vertical, 13).background(Workbench.background)
    }

    @ViewBuilder private func commands(_ issue: SyncIssue) -> some View {
        if issue.canOpenConflict {
            Button(tr("比较版本"), systemImage: "rectangle.split.2x1") { local.comparison = issue }
            Button(tr("在访达显示冲突副本")) { workspace.openConflict(issue) }
        }
        if issue.canRetry { Button(tr("重试")) { workspace.retryIssue(issue) } }
        if issue.isAuthorization { Button(tr("管理连接"), action: openConnection) }
        if issue.canReveal { Button(tr("在访达中显示")) { workspace.revealIssue(issue) } }
        Button(tr("复制诊断")) { workspace.copyIssueDiagnostic(issue) }.help(tr("复制已脱敏的问题摘要"))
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
        if issue.isHistorical { return "clock" }
        if issue.canOpenConflict { return "doc.on.doc" }
        return issue.isAuthorization ? "key" : "exclamationmark.circle"
    }
}
