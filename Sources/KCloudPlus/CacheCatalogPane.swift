import SwiftUI

private enum CatalogView: String, CaseIterable {
    case large = "大文件", folder = "按目录", duplicates = "重复文件"
}

private enum CatalogPrompt: Identifiable {
    case release([CacheResident]), digest([CacheResident]), limit(Int)
    var id: String {
        switch self { case .release: "release"; case .digest: "digest"; case .limit: "limit" }
    }
    var title: String {
        switch self {
        case .limit(let size): tr("将访达缓存目标设为 \(size) GiB？")
        case .release(let rows): tr("校验并释放 \(rows.count) 个访达下载？")
        case .digest(let rows): tr("核对 \(rows.count) 个同大小文件？")
        }
    }
    var message: String {
        switch self {
        case .limit: return tr("下次定期检查时，依次请求 macOS 释放较久未用的普通下载。保留、排除、待同步或正在使用的项目可能让占用超过目标。")
        case .release(let rows):
            let blocks = rows.reduce(0) { $0 + $1.bytes }
            let read = rows.reduce(0) { $0 + $1.logical }
            return tr("选中项目共占 \(WorkspaceFormat.bytes(blocks))，预计需回读 \(WorkspaceFormat.bytes(read))。逐项复核状态与云端 SHA-256，内容不一致或状态不明会跳过。保留云端文件。")
        case .digest(let rows):
            return tr("读取 \(WorkspaceFormat.bytes(rows.reduce(0) { $0 + $1.logical })) 本机数据计算 SHA-256，只列出内容相同的文件。读取可能更新访问时间，极少数情况下 macOS 可能重新下载文件。")
        }
    }
}

@MainActor private final class CatalogState: ObservableObject {
    @Published var section = CatalogView.large
    @Published var days = 0
    @Published var path = [String]()
    @Published var selected = Set<String>()
    @Published var prompt: CatalogPrompt?
    @Published var showPolicy = false
    @Published var open = false
    @Published var visible = 8
    @Published var message = ""
    @Published var matches: [String: String] = [:]
    @Published var work: Task<Void, Never>?
    @Published var policy: FinderCachePolicy?
    @Published var status = ""
    func reset() {
        selected.removeAll()
        visible = 8
    }

    func configure(_ request: CacheToolRequest, account: String, workspace: WorkspaceModel) {
        guard work == nil else { return }
        work = Task {
            defer { work = nil }
            do {
                let value = try await NativeProviderHost.cacheTool(account: account, request)
                guard let current = value.policy else { throw CloudFailure(tr("访达未返回缓存策略。")) }
                policy = current
                status = tr("已更新此账号的访达缓存策略。")
                reset()
                workspace.refreshCacheUsage()
            } catch { status = tr("未能更改策略。\(error.localizedDescription)") }
        }
    }

    func execute(_ action: CatalogPrompt, account: String, workspace: WorkspaceModel) {
        guard work == nil else { return }
        let targets: [CacheResident]
        let hashing: Bool
        switch action {
        case .limit(let number):
            configure(.init(action: .limit, limit: number), account: account, workspace: workspace)
            return
        case .release(let rows): targets = rows; hashing = false
        case .digest(let rows): targets = rows; hashing = true; matches = [:]
        }
        work = Task {
            defer { work = nil }
            var results = [String: String](), completed = 0, skipped = 0
            var problem: String?
            for (index, item) in targets.enumerated() {
                guard !Task.isCancelled else { break }
                message = (hashing ? tr("比对内容") : tr("校验与释放")) + tr(" · \(index + 1) / \(targets.count) · ") + item.name
                do {
                    let report = try await NativeProviderHost.cacheTool(account: account, .init(action: hashing ? .digest : .release, row: item))
                    if hashing, let digest = report.digest { results[item.id] = digest; completed += 1 }
                    else if report.released == true { completed += 1 }
                    else { skipped += 1; problem = tr("访达暂未确认释放，请关闭占用该文件的应用后刷新。") }
                } catch {
                    if Task.isCancelled { break }
                    skipped += 1
                    if problem == nil { problem = error.localizedDescription }
                }
            }
            let stopped = Task.isCancelled ? tr("已停止 · ") : ""
            if hashing {
                let groups = Dictionary(grouping: results.keys, by: { results[$0]! }).filter { $0.value.count > 1 }
                matches = results.filter { groups[$0.value] != nil }
                message = stopped + tr("核对 \(completed) 项，\(groups.count) 组内容相同，跳过 \(skipped) 项。")
            } else {
                message = stopped + tr("访达已释放 \(completed) 项，\(skipped) 项暂未释放。")
                reset()
                matches.removeAll()
                workspace.refreshCacheUsage()
                workspace.refreshRecentUploadCopies()
            }
            if let problem { message += " " + problem }
        }
    }
}

/// A read-only ranking until a user confirms the exact list of files to release.
@MainActor struct CacheCatalogPane: View {
    let account: String
    let usage: CacheDiskUsage
    @ObservedObject var workspace: WorkspaceModel
    @StateObject private var state = CatalogState()

    private var catalog: [CacheResident] { usage.catalog ?? [] }
    private var policy: FinderCachePolicy { state.policy ?? usage.policy ?? .init() }
    private var filtered: [CacheResident] { CacheResident.ranked(catalog, idleDays: state.days) }
    private var candidates: [CacheResident] { CacheResident.potentialMatches(filtered) }
    private var busy: Bool { state.work != nil || workspace.uploadCopiesBusy || workspace.cacheUsageBusy }

    private var rows: [CacheResident] {
        switch state.section {
        case .large: return Array(filtered.prefix(100))
        case .folder:
            return filtered.filter { $0.path.dropLast().elementsEqual(state.path) }
        case .duplicates:
            return filtered.filter { state.matches[$0.id] != nil }.sorted { (state.matches[$0.id] ?? "") < (state.matches[$1.id] ?? "") }
        }
    }
    private var selected: [CacheResident] {
        rows.filter { state.selected.contains($0.id) && $0.selectable && !policy.excludes($0.parents) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(tr("访达缓存明细"), systemImage: "externaldrive").font(Workbench.section)
                Spacer()
                Button {
                    state.showPolicy.toggle()
                } label: {
                    Label(policy.limitGiB == 0 ? tr("设置容量与排除") : tr("目标 \(policy.limitGiB) GiB"), systemImage: "slider.horizontal.3")
                }.mochiSecondaryControl().controlSize(.small)
            }
            if state.showPolicy { settings }
            if !state.status.isEmpty { Text(state.status).font(Workbench.note).foregroundStyle(Workbench.stone) }
            DisclosureGroup(isExpanded: $state.open) {
                controls.padding(.top, 10)
                if state.section == .folder { hierarchy }
                if state.section == .duplicates { duplicatePrompt }
                list
            } label: {
                Text(catalog.isEmpty ? tr("暂无已下载文件") : tr("查看 \(catalog.count) 个文件的占用、目录与重复内容"))
                    .font(Workbench.label).foregroundStyle(Workbench.ink)
            }
            if state.work != nil || !state.message.isEmpty {
                HStack {
                    if state.work != nil { ProgressView().controlSize(.small) }
                    Text(state.message).font(Workbench.note).foregroundStyle(Workbench.stone)
                        .lineLimit(3).truncationMode(.middle).textSelection(.enabled)
                    Spacer()
                    if state.work != nil && !state.message.isEmpty {
                        Button(tr("停止")) { state.work?.cancel() }.mochiSecondaryControl().controlSize(.small)
                    }
                }
            }
            if let omitted = usage.omittedCount, omitted > 0 {
                Text(tr("受清单长度限制，另有 \(omitted) 项未列入排行、目录和查重。顶部容量包含所有可统计的数据块。"))
                    .font(Workbench.note).foregroundStyle(Workbench.stone)
            }
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading).mochiPaper()
        .onChange(of: state.section) { _, _ in state.reset(); state.path = []; state.message = "" }
        .onChange(of: state.days) { _, _ in state.reset(); state.matches = [:]; state.message = "" }
        .onChange(of: usage.catalog) { _, _ in state.reset(); state.matches = [:] }
        .onDisappear { state.work?.cancel() }
        .alert(state.prompt?.title ?? "", isPresented: Binding(get: { state.prompt != nil }, set: { if !$0 { state.prompt = nil } }), presenting: state.prompt) { action in
            Button(tr("取消"), role: .cancel) {}
            Button(tr("继续")) { state.execute(action, account: account, workspace: workspace) }
        } message: { action in Text(action.message) }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(tr("访达缓存目标")).font(Workbench.label)
                Spacer()
                Picker(tr("访达缓存目标"), selection: Binding(get: { policy.limitGiB }, set: { size in
                    if size == 0 { edit(.init(action: .limit, limit: 0)) }
                    else { state.prompt = .limit(size) }
                })) {
                    ForEach(FinderCachePolicy.limits, id: \.self) { Text($0 == 0 ? tr("不限制") : "\($0) GiB").tag($0) }
                }.labelsHidden().frame(width: 122).disabled(busy)
            }
            Text(tr("定期检查时优先释放较久未使用的普通下载。实际回收由 macOS 决定。"))
            Divider()
            smartRules
            Divider()
            Text(tr("排除自动清理 · \(policy.exclusions.count) 个目录")).font(Workbench.label).foregroundStyle(Workbench.ink)
            Text(tr("展开明细，在「按目录」中添加排除。规则跟随访达项目，显示名称取自添加时。"))
            ForEach(policy.exclusions.keys.sorted(), id: \.self) { key in
                HStack {
                    Label(policy.exclusions[key] ?? tr("保留目录"), systemImage: "folder.badge.minus")
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button(tr("取消排除")) { edit(.init(action: .include, folder: key)) }
                        .mochiSecondaryControl().controlSize(.small).disabled(busy)
                }
            }
        }.font(Workbench.note).foregroundStyle(Workbench.stone)
            .padding(12).background(Workbench.binder.opacity(0.55), in: RoundedRectangle(cornerRadius: 9))
    }

    private var smartRules: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(tr("按类型设置闲置保留时间"), isOn: Binding(get: { policy.smart != nil },
                set: { edit(.init(action: .smart, smart: $0 ? SmartCacheRules() : nil)) }))
                .toggleStyle(.switch).controlSize(.small).font(Workbench.label).foregroundStyle(Workbench.ink)
            if let smart = policy.smart {
                smartPicker(tr("视频"), icon: "film", key: \.movies, rules: smart)
                smartPicker(tr("压缩包与磁盘映像"), icon: "archivebox", key: \.archives, rules: smart)
                smartPicker(tr("办公文档与 PDF"), icon: "doc.text", key: \.documents, rules: smart)
                Toggle(tr("近七天打开至少三次，延长到至少七天"), isOn: Binding(get: { smart.extendFrequent }, set: { flag in
                    var value = smart
                    value.extendFrequent = flag
                    edit(.init(action: .smart, smart: value))
                }))
                Text(tr("按访达报告的使用记录估算，半小时内合并计数。仅影响自动清理，保留项和排除目录优先，磁盘紧张时普通缓存会提前释放。"))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.disabled(busy)
    }
    private func smartPicker(_ label: String, icon: String, key: WritableKeyPath<SmartCacheRules, Int>, rules: SmartCacheRules) -> some View {
        HStack {
            Label(label, systemImage: icon)
            Spacer()
            Picker(label, selection: Binding(get: { rules[keyPath:key] }, set: { n in
                var value = rules
                value[keyPath:key] = n
                edit(.init(action: .smart, smart: value))
            })) {
                ForEach(SmartCacheRules.intervals, id: \.self) { hours in
                    Text(hours == 0 ? tr("跟随全局") : hours < 24 ? tr("\(hours) 小时") : tr("\(hours / 24) 天")).tag(hours)
                }
            }.labelsHidden().frame(width: 122)
        }
    }

    private func edit(_ request: CacheToolRequest) {
        state.configure(request, account: account, workspace: workspace)
    }

    private var controls: some View {
        HStack {
            Picker(tr("查看方式"), selection: $state.section) {
                ForEach(CatalogView.allCases, id: \.self) { Text(MochiLanguage.label($0.rawValue)).tag($0) }
            }.labelsHidden().mochiAdaptivePicker()
            Spacer()
            Picker(tr("使用时间"), selection: $state.days) {
                Text(tr("全部时间")).tag(0)
                ForEach([7, 30, 90], id: \.self) { Text(tr("\($0) 天未使用")).tag($0) }
            }.labelsHidden().frame(width: 126)
        }.controlSize(.small).disabled(busy)
    }

    private var hierarchy: some View {
        let level = state.path
        let folders = CacheResident.folders(filtered, at: level)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Button { if !state.path.isEmpty { state.path.removeLast() }; state.reset() }
                    label: { Image(systemName: "chevron.backward") }
                    .mochiSecondaryControl().controlSize(.small).disabled(level.isEmpty || busy).accessibilityLabel(tr("上级目录"))
                Text(level.isEmpty ? tr("123云盘") : level.joined(separator: " / ")).font(Workbench.label).lineLimit(1).truncationMode(.middle)
            }
            ForEach(Array(folders.prefix(state.visible)), id: \.name) { group in
                HStack(spacing: 9) {
                    Button {
                        state.path.append(group.name); state.reset()
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "folder.fill").foregroundStyle(Workbench.storageHeld)
                            Text(group.name).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(WorkspaceFormat.bytes(group.bytes)).monospacedDigit()
                            Image(systemName: "chevron.forward").foregroundStyle(Workbench.stone)
                        }.contentShape(Rectangle()).frame(minHeight: 26)
                    }.buttonStyle(.plain).disabled(busy)
                    if let parent = group.items.first?.parents.dropFirst(level.count).first {
                        let excluded = policy.exclusions[parent] != nil
                        Button(excluded ? tr("取消排除") : tr("排除清理")) { edit(.init(action: excluded ? .include : .exclude, folder: parent)) }
                            .mochiSecondaryControl().controlSize(.small).disabled(busy)
                    }
                }
            }
            if folders.count > state.visible { loadMore }
        }.padding(.top, 9)
    }

    private var duplicatePrompt: some View {
        let items = Array(candidates.prefix(200))
        return VStack(alignment: .leading, spacing: 6) {
            Text(tr("本机有 \(candidates.count) 项大小相同。仅比对所列文件的 SHA-256，不删除任何云端文件。"))
                .font(Workbench.note).foregroundStyle(Workbench.stone)
            if items.count > 1 {
                Button(tr("核对\(candidates.count > items.count ? tr("前 ") : " ")\(items.count) 项内容…")) {
                    state.prompt = .digest(items)
                }.mochiSecondaryControl().controlSize(.small).disabled(busy)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 9)
    }

    private var list: some View {
        let files = rows
        let visible = files.prefix(state.visible)
        let selection = selected
        return VStack(alignment: .leading, spacing: 2) {
            if state.section == .large {
                Text(tr("按实际占用列出前 100 项。时间取访达与本机记录中较晚的访问时间。"))
                    .font(Workbench.note).foregroundStyle(Workbench.stone).padding(.bottom, 6)
            }
            if files.isEmpty && state.section == .large {
                Text(tr("当前没有符合条件的下载。")).font(Workbench.note).foregroundStyle(Workbench.stone)
            }
            ForEach(Array(visible)) { file in
                Divider()
                row(file)
            }
            if files.count > visible.count { loadMore }
            if !files.isEmpty {
                HStack {
                    let available = Set(visible.filter { $0.selectable && !policy.excludes($0.parents) }.map(\.id))
                    Button(selection.isEmpty ? tr("选择可释放项") : tr("取消选择")) {
                        state.selected = selection.isEmpty ? available : []
                    }.mochiSecondaryControl().disabled(busy || available.isEmpty)
                    Spacer()
                    Text(tr("选中 \(selection.count) 项 · ") + WorkspaceFormat.bytes(selection.reduce(0) { $0 + $1.bytes }))
                        .font(Workbench.note).monospacedDigit().foregroundStyle(Workbench.stone)
                    Button(tr("校验并释放…")) { state.prompt = .release(selection) }
                        .buttonStyle(MochiButtonStyle()).disabled(busy || selection.isEmpty)
                }.controlSize(.small).padding(.top, 9)
            }
        }.padding(.top, 8)
    }

    private var loadMore: some View {
        Button(tr("显示更多")) { state.visible += 20 }.mochiSecondaryControl().controlSize(.small)
    }

    private func row(_ file: CacheResident) -> some View {
        HStack(spacing: 8) {
            Toggle(file.name, isOn: Binding(get: { state.selected.contains(file.id) }, set: { on in
                if on { state.selected.insert(file.id) } else { state.selected.remove(file.id) }
            })).labelsHidden().toggleStyle(.checkbox).accessibilityLabel(tr("选择 ") + file.name)
                .disabled(busy || !file.selectable || policy.excludes(file.parents))
            FileGlyph(name: file.name, directory: false, side: 22)
            VStack(alignment: .leading, spacing: 4) {
                Text(file.name).font(Workbench.label).lineLimit(1).truncationMode(.middle)
                Text(file.folder.isEmpty ? tr("123云盘") : file.folder).font(Workbench.meta).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(Workbench.stone)
                if state.section == .duplicates, let hash = state.matches[file.id] {
                    Text(tr("SHA-256 · ") + hash.prefix(12)).font(.system(size: 11, design: .monospaced)).foregroundStyle(Workbench.verified)
                        .help(hash)
                }
            }.help(file.path.joined(separator: "/"))
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Text(WorkspaceFormat.bytes(file.bytes)).font(Workbench.label).monospacedDigit()
                Text(file.reason ?? (file.state == .held ? tr("长期或限期保留") :
                      file.accessed.formatted(date: .abbreviated, time: .omitted) + tr(" 访问")))
                    .font(Workbench.meta).foregroundStyle(Workbench.stone).lineLimit(1)
            }.layoutPriority(1)
        }.padding(.vertical, 6)
    }
}
