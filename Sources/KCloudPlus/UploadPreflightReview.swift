import AppKit
import SwiftUI

@MainActor
final class DropPreflightPresenter: NSObject, NSWindowDelegate, ObservableObject {
    enum Phase { case scanning, review, differences, delivering, done }

    private static var active: [ObjectIdentifier: DropPreflightPresenter] = [:]
    private static var terminating = false
    static var hasActiveDelivery: Bool { DeliveryDesk.hasActiveDelivery || active.values.contains { $0.phase == .delivering } }

    static func stopForQuit() async {
        terminating = true
        let sessions = Array(active.values)
        let pending = sessions.compactMap(\.task)
        sessions.forEach { $0.stop() }
        await DeliveryDesk.stopForQuit()
        for task in pending { await task.value }
    }

    @Published private(set) var phase = Phase.scanning
    @Published private(set) var stopped = false
    @Published var plan: UploadPreflight?
    @Published private(set) var detail = ""
    @Published private(set) var delivered: [URL] = []
    @Published private(set) var errors: [String] = []
    @Published var differenceID: UUID?
    @Published private(set) var comparisonBusy = false
    @Published var comparisonError: String?
    @Published private(set) var updatedFolders: [URL] = []
    @Published private(set) var updatedCount = 0
    @Published private(set) var createdDirectoryCount = 0
    @Published var keepProofs = false
    @Published var estimatedMB = 10
    @Published var freeBytes: Int64?
    @Published private(set) var reportID: UUID?
    let destination: URL
    let domainRoot: URL
    let account: String
    let workspace: WorkspaceModel
    let sources: [URL]
    private var task: Task<Void, Never>?
    private var scoped: [URL] = []
    private var window: NSWindow?

    init(sources: [URL], destination: URL, domainRoot: URL, account: String, workspace: WorkspaceModel) {
        self.sources = sources
        self.destination = destination
        self.domainRoot = domainRoot
        self.account = account
        self.workspace = workspace
    }

    static func present(sources: [URL], destination: URL, domainRoot: URL, account: String, workspace: WorkspaceModel) {
        guard !terminating, !sources.isEmpty else { return }
        let session = DropPreflightPresenter(sources: sources, destination: destination, domainRoot: domainRoot,
                                             account: account, workspace: workspace)
        active[ObjectIdentifier(session)] = session
        session.open()
    }

    private func open() {
        let controller = NSHostingController(rootView: UploadPreflightReview(session: self))
        controller.sizingOptions = []
        let window = NSWindow(contentViewController: controller)
        window.title = tr("投递前检查")
        window.backgroundColor = NSColor(Workbench.background)
        window.setContentSize(.init(width: 638, height: 525))
        window.minSize = .init(width: 520, height: 405)
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.center()
        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        scoped = (sources + [destination, domainRoot]).filter { $0.startAccessingSecurityScopedResource() }
        task = Task {
            do {
                let endpoint = try workspace.dropEndpoint(account: account)
                freeBytes = CacheDiskPressure.available(at: FileManager.default.temporaryDirectory)
                plan = try await UploadPreflight.inspect(sources: sources, destination: destination, root: domainRoot, endpoint: endpoint)
                try Task.checkCancellation()
                phase = .review
            } catch {
                detail = error is CancellationError ? tr("检查已取消。") : error.localizedDescription
                phase = .done
            }
            finishTask()
        }
    }

    private func finishTask() {
        task = nil
        if window == nil { releaseSession() }
    }

    private func releaseSession() {
        scoped.forEach { $0.stopAccessingSecurityScopedResource() }
        scoped.removeAll()
        Self.active[ObjectIdentifier(self)] = nil
    }

    func windowWillClose(_ notification: Notification) {
        task?.cancel()
        window = nil
        if task == nil { releaseSession() }
    }

    func close() { window?.close() }

    func stopComparison() { task?.cancel() }

    func stop() {
        stopped = true
        task?.cancel()
    }

    func setName(_ name: String, for id: UUID) {
        guard let index = plan?.items.firstIndex(where: { $0.id == id }) else { return }
        plan?.items[index].name = name
    }

    func setSelected(_ selected: Bool, for id: UUID) {
        guard let index = plan?.items.firstIndex(where: { $0.id == id }) else { return }
        plan?.items[index].selected = selected
    }

    func omitTemporary(_ value: Bool, for id: UUID) {
        guard let i = plan?.items.firstIndex(where: { $0.id == id }) else { return }
        plan?.items[i].omitTemporary = value
    }

    func showDifferences(_ id: UUID) {
        guard phase == .review, let plan, let i = plan.items.firstIndex(where: { $0.id == id }),
              let name = plan.items[i].existingFolderName else { return }
        let row = plan.items[i]
        differenceID = id
        phase = .differences
        comparisonError = nil
        guard row.update == nil else { return }
        comparisonBusy = true
        detail = tr("正在读取云端目录…")
        task = Task {
            do {
                try plan.validateDestination(forUpdate: row)
                try await workspace.validateDropDomain(account: account, root: domainRoot)
                let c = try workspace.dropCredentials(account: account)
                let path = try DropDestinations.components(of: destination, in: domainRoot)
                let url = try (path + [name]).reduce(c.endpoint) { try DAVFiles.safeChildURL(endpoint: c.endpoint, directory: $0, name: $1) }
                let root = try await ProviderDAVWrites.require(url, c)
                let diff = try await FolderUpdate.compare(row, root: root) { folder in
                    try await DAVFiles.list(endpoint: c.endpoint, username: c.username, password: c.password,
                                            directory: folder, requireComplete: true)
                }
                try Task.checkCancellation()
                self.plan?.items[i].update = diff
            } catch { comparisonError = error.localizedDescription }
            comparisonBusy = false
            finishTask()
        }
    }

    func finishComparison(keep: Bool) {
        guard !comparisonBusy, let index = plan?.items.firstIndex(where: { $0.id == differenceID }) else { return }
        if !keep { plan?.items[index].update = nil }
        if keep, plan?.items[index].update?.selected.isEmpty == true { plan?.items[index].selected = false }
        if keep, plan?.items[index].update?.selected.isEmpty == false {
            plan?.items[index].selected = true
            plan?.items[index].omitTemporary = false
        }
        phase = .review
        differenceID = nil
        comparisonError = nil
    }

    func selectDifference(_ path: String, selected: Bool) {
        guard !comparisonBusy, let i = plan?.items.firstIndex(where: { $0.id == differenceID }),
              let j = plan?.items[i].update?.entries.firstIndex(where: { $0.path == path }),
              plan?.items[i].update?.entries[j].canSelect == true else { return }
        plan?.items[i].update?.entries[j].selected = selected
    }

    func verifyDifference(_ path: String) {
        guard !comparisonBusy, let i = plan?.items.firstIndex(where: { $0.id == differenceID }),
              let row = plan?.items[i], let update = row.update,
              let j = update.entries.firstIndex(where: { $0.path == path }) else { return }
        comparisonBusy = true
        comparisonError = nil
        detail = tr("正在核对 “\(path)” 的云端内容…")
        task = Task {
            do {
                let c = try workspace.dropCredentials(account: account)
                let verified = try await update.verify(update.entries[j], source: row, credentials: c)
                try Task.checkCancellation()
                plan?.items[i].update?.entries[j] = verified
            } catch { comparisonError = path + tr(" · ") + error.localizedDescription }
            comparisonBusy = false
            finishTask()
        }
    }

    func deliver(confirmingReplacements: Bool = false) {
        guard !Self.terminating, phase == .review, let plan else { return }
        let selected = plan.items.filter { $0.selected && $0.canSelect && $0.update?.selected.isEmpty != true }
        guard !selected.isEmpty, selected.allSatisfy({ plan.nameProblem(for: $0) == nil }),
              confirmingReplacements || !selected.contains(where: { $0.update?.selected.contains(where: { $0.kind == .changed }) == true }) else { return }
        phase = .delivering
        task = Task {
            let batch = UUID()
            var manifest: DeliveryManifest?
            var submitted = Set<UUID>()
            do {
                try await workspace.validateDropDomain(account: account, root: domainRoot)
                let protection = try await NativeProviderHost.protectedTrash(account: account, .init(action: .rules))
                guard protection.globalWriteHold == nil else { throw CloudFailure(tr("已暂停写入，请在「最近删除」中复核。")) }
                detail = keepProofs ? tr("正在计算本机内容指纹…") : tr("正在记录文件与空目录…")
                let record = try await DeliveryManifest.prepare(plan, account: account, batch: batch, hashContents: keepProofs)
                try await DeliveryArchive.shared.save(record)
                manifest = record
                reportID = record.id
                for (index, row) in selected.enumerated() {
                    try Task.checkCancellation()
                    detail = tr("正在准备 \(index + 1)/\(selected.count) · \(row.outputName)")
                    do {
                        let priorFailures = errors.count
                        if let update = row.update {
                            let c = try workspace.dropCredentials(account: account)
                            try plan.validateDestination(forUpdate: row)
                            let authorize: @Sendable () async throws -> Void = { [self] in
                                try await workspace.validateDropDomain(account: account, root: domainRoot)
                                try plan.validateDestination(forUpdate: row)
                            }
                            await ProviderRecovery.recover(c, authorize: authorize)
                            let rules = try await NativeProviderHost.protectedTrash(account: account, .init(action: .rules))
                            guard rules.globalWriteHold == nil else { throw CloudFailure(tr("已暂停写入，请在「最近删除」中复核。")) }
                            guard try BrowserSafety.relative(update.root.url, endpoint: c.endpoint).first != rules.reservedDirectory else {
                                throw CloudFailure(tr("不能覆盖云端恢复区。"))
                            }
                            try await update.deliver(source: row, credentials: c, rules: rules, validate: authorize, announce: { path in
                                self.detail = tr("正在更新 ") + row.outputName + "/" + path
                            }, completed: { result in
                                let folder = self.destination.appendingPathComponent(row.outputName, isDirectory: true)
                                if !self.updatedFolders.contains(folder) { self.updatedFolders.append(folder) }
                                var contentChecked = false
                                switch result {
                                case .directory: self.createdDirectoryCount += 1
                                case .file(let path, let entry, let proof):
                                    self.updatedCount += 1
                                    do {
                                        let relative = try BrowserSafety.relative(entry.url, endpoint: c.endpoint)
                                        let checked = update.entries.first(where: { $0.path == path })?.kind == .changed || rules.requiresVerification(relative)
                                        contentChecked = checked
                                        try self.workspace.recordFolderUpdate(entry, proof: proof, batch: batch, account: self.account, verified: checked)
                                    }
                                    catch { self.errors.append(path + tr(" 已提交，但保存上传指纹失败。")) }
                                }
                                manifest?.acknowledge(result, parent: row.id, verified: contentChecked)
                                if let saved = manifest {
                                    do { try await DeliveryArchive.shared.save(saved) }
                                    catch { self.errors.append(tr("无法保存增量提交检查点。")) }
                                }
                            }, report: { self.errors.append($0) })
                        } else {
                            let url = try await plan.deliver(row) { [self] in
                                try await workspace.validateDropDomain(account: account, root: domainRoot)
                                let rules = try await NativeProviderHost.protectedTrash(account: account, .init(action: .rules))
                                guard rules.globalWriteHold == nil else { throw CloudFailure(tr("已暂停写入，请在「最近删除」中复核。")) }
                                let path = try DropDestinations.components(of: plan.destination, in: domainRoot) + [row.outputName]
                                guard path.first != rules.reservedDirectory else { throw DAVFileError.invalidPath }
                            }
                            delivered.append(url)
                            manifest?.markSubmitted([row.id])
                            if let saved = manifest { try await DeliveryArchive.shared.save(saved) }
                        }
                        if priorFailures == errors.count { submitted.insert(row.id) }
                    } catch is CancellationError { throw CancellationError() }
                    catch { errors.append(tr("\(row.outputName) · \(error.localizedDescription)")) }
                }
                detail = deliverySummary
                let excluded = plan.items.count - selected.count
                if excluded > 0 { detail += tr("，跳过 \(excluded) 个顶层项目") }
                if !errors.isEmpty { detail += tr("，\(errors.count) 条提示") }
            } catch {
                detail = error is CancellationError ? tr("已停止。")+deliverySummary : error.localizedDescription
            }
            if var record = manifest {
                record.markSubmitted(submitted)
                do {
                    try await DeliveryArchive.shared.save(record)
                    DeliveryDesk.submitted(record, workspace: workspace)
                } catch { errors.append(tr("无法更新整包核对清单。\(error.localizedDescription)")) }
            }
            if updatedCount + createdDirectoryCount > 0 {
                workspace.refresh()
                try? await NativeProviderHost.refresh(account: account)
            }
            workspace.refreshFinderActivity()
            phase = .done
            finishTask()
        }
    }

    private var deliverySummary: String {
        var parts: [String] = []
        if !delivered.isEmpty { parts.append(tr("已交给访达同步 \(delivered.count) 项")) }
        if updatedCount > 0 { parts.append(tr("云端已更新 \(updatedCount) 个文件")) }
        if createdDirectoryCount > 0 { parts.append(tr("已创建 \(createdDirectoryCount) 个云端文件夹")) }
        return parts.isEmpty ? tr("本次未提交项目") : parts.joined(separator: "，")
    }

}

private struct UploadPreflightReview: View {
    @ObservedObject var session: DropPreflightPresenter
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    @ViewState private var confirmsReplacement = false

    private var folders: [String] {
        [tr("123云盘")] + session.destination.standardizedFileURL.pathComponents
            .dropFirst(session.domainRoot.standardizedFileURL.pathComponents.count)
    }

    private var stroke: Color { contrast == .increased ? .secondary : Workbench.border }
    private static let folderArt = Bundle.main.url(forResource: "VolumeFolder", withExtension: "png").flatMap(NSImage.init(contentsOf:))

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                destinationHeader
                Rectangle()
                    .fill(stroke.opacity(contrast == .increased ? 1 : 0.8))
                    .frame(height: 1)
                    .mask(Canvas { context, size in
                        var line = Path()
                        line.move(to: CGPoint(x: 0, y: 0.5))
                        line.addLine(to: CGPoint(x: size.width, y: 0.5))
                        context.stroke(line, with: .color(.white), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    })
                    .padding(.horizontal, 16)
                    .accessibilityHidden(true)
                phaseContent
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .mochiPaper()
            .background(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 11).fill(Workbench.inset)
                    .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(stroke, lineWidth: 0.7) }
                    .padding(.horizontal, 3).offset(y: 3).accessibilityHidden(true)
            }
            .padding(.horizontal, 16).padding(.top, 16)
            controls
        }
        .background(Workbench.background)
        .alert(tr("确认替换所选的云端文件？"), isPresented: $confirmsReplacement) {
            Button(tr("取消"), role: .cancel) { }
            Button(tr("替换并投递"), role: .destructive) { session.deliver(confirmingReplacements: true) }
        } message: {
            Text(tr("已勾选替换 \(replacementCount) 个文件。提交时将再次核对原件内容。云端已变化的文件将跳过并报告。"))
        }
    }

    private var replacementCount: Int {
        session.plan?.items.filter { $0.canSelect && $0.selected }.reduce(0) {
            $0 + ($1.update?.selected.filter { $0.kind == .changed }.count ?? 0)
        } ?? 0
    }

    private var destinationHeader: some View {
        HStack(spacing: 12) {
            Group {
                if let art = Self.folderArt {
                    Image(nsImage: art).resizable().interpolation(.high).scaledToFit()
                } else { FileGlyph(name: "", directory: true, side: 48) }
            }
            .frame(width: 66, height: 50).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(tr("投递到")).font(.caption).foregroundStyle(.secondary)
                Text(folders.last ?? tr("123云盘")).font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Workbench.ink).lineLimit(1).truncationMode(.middle)
                    .accessibilityAddTraits(.isHeader)
                if folders.count > 1 {
                    Text(folders.dropLast().joined(separator: " › ")).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            .help(folders.joined(separator: " › "))
            Spacer(minLength: 6)
            if let plan = session.plan, session.phase == .review {
                let bytes = plan.plannedBytes
                VStack(alignment: .trailing, spacing: 4) {
                    Text(tr("已检查 \(plan.items.count) 项")).font(.callout.weight(.medium))
                    Text(WorkspaceFormat.bytes(bytes)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }.accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(Workbench.sand.opacity(scheme == .dark ? 0.28 : 0.34))
    }

    private func estimate(_ plan: UploadPreflight) -> some View {
        let planned = plan.plannedBytes
        let seconds = Double(planned) / Double(session.estimatedMB * 1_000_000)
        return HStack(spacing: 8) {
            Menu {
                ForEach([1, 2, 5, 10, 20, 50, 100], id: \.self) { value in
                    Button("\(value) MB/s") { session.estimatedMB = value }
                }
            } label: { Text(tr("按 \(session.estimatedMB) MB/s")) }
                .menuStyle(.borderlessButton).fixedSize().help(tr("按所选网络速率估算上传用时，不含排队和回读"))
            Text(tr("约 ") + (seconds < 1 ? tr("1 秒内") : (TransferReadout.eta(seconds) ?? tr("较长时间")))).monospacedDigit()
            Spacer(minLength: 2)
            if let available = session.freeBytes {
                Text(tr("本机可用 ") + WorkspaceFormat.bytes(available)).foregroundStyle(available < planned ? Workbench.warning : Workbench.stone)
                    .help(available < planned ? tr("可用空间小于所选总量。请确认能容纳投递暂存副本。") : tr("投递会先生成本机暂存副本。"))
            }
        }.font(Workbench.meta).foregroundStyle(Workbench.stone).padding(.horizontal, 16).padding(.bottom, 9)
    }

    @ViewBuilder private var phaseContent: some View {
        switch session.phase {
        case .scanning, .delivering:
            VStack(spacing: 12) {
                ProgressView().controlSize(.regular)
                Text(session.phase == .scanning ? tr("正在检查所选文件…") : session.detail).lineLimit(2)
                if session.stopped { Text(tr("正在结束当前文件操作…")).font(.caption).foregroundStyle(.secondary) }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        case .review:
            if let plan = session.plan {
                HStack(spacing: 12) {
                    Toggle(tr("保存本机 SHA-256"), isOn: $session.keepProofs).toggleStyle(.checkbox)
                        .help(tr("读取本机源文件并保存指纹。投递后可在整包核对中手动下载云端文件并比对。"))
                    Spacer()
                    Button(tr("修正名称")) { session.plan?.repairNames() }.mochiSecondaryControl()
                        .help(tr("修正非法字符和重名，只调整投递副本。"))
                }.font(Workbench.note).padding(.horizontal, 16).padding(.vertical, 9)
                estimate(plan)
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(plan.items) { row in
                            item(row, plan: plan)
                            if row.id != plan.items.last?.id { Divider() }
                        }
                    }.padding(.horizontal, 16)
                }
            }
        case .differences:
            if let row = session.plan?.items.first(where: { $0.id == session.differenceID }) {
                FolderUpdateReview(row: row, session: session)
            }
        case .done:
            VStack(alignment: .leading, spacing: 11) {
                let success = (!session.delivered.isEmpty || session.updatedCount + session.createdDirectoryCount > 0) && session.errors.isEmpty
                Label(session.detail, systemImage: success ? "tray.and.arrow.up" : "info.circle")
                    .font(.headline).foregroundStyle(success ? Workbench.verified : Workbench.ink).textSelection(.enabled)
                if !session.delivered.isEmpty || session.updatedCount > 0 {
                    Text(tr("投递后会分批核对云端目录。请在整包核对完成前保留原件。")).foregroundStyle(.secondary)
                }
                if let report = session.reportID {
                    Button(tr("查看整包核对…")) { DeliveryDesk.show(workspace: session.workspace, report: report) }.mochiSecondaryControl()
                }
                if !session.delivered.isEmpty || !session.updatedFolders.isEmpty {
                    Button(tr("在访达中显示")) { NSWorkspace.shared.activateFileViewerSelecting(session.delivered + session.updatedFolders) }
                        .buttonStyle(MochiButtonStyle())
                }
                if !session.errors.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(session.errors.indices, id: \.self) { Text(session.errors[$0]).textSelection(.enabled) }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                Spacer(minLength: 0)
            }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            if let plan = session.plan, session.phase == .review {
                let skipped = plan.items.filter { !$0.canSelect || !$0.selected }.count
                if skipped > 0 {
                    Label(tr("跳过 \(skipped) 项"), systemImage: "minus.circle")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            switch session.phase {
            case .scanning, .review:
                Button(tr("取消")) { session.close() }.keyboardShortcut(.cancelAction)
                    .mochiSecondaryControl()
                if let plan = session.plan, session.phase == .review {
                    let selected = plan.items.filter { $0.canSelect && $0.selected && $0.update?.selected.isEmpty != true }
                    Button {
                        if replacementCount > 0 { confirmsReplacement = true } else { session.deliver() }
                    } label: { Label(tr("投递 \(selected.count) 项"), systemImage: "tray.and.arrow.down") }
                        .keyboardShortcut(.defaultAction).buttonStyle(MochiButtonStyle())
                        .disabled(selected.isEmpty || selected.contains { plan.nameProblem(for: $0) != nil })
                }
            case .differences:
                if session.comparisonBusy {
                    Button(tr("取消检查")) { session.stopComparison() }.mochiSecondaryControl()
                } else {
                    Button(tr("另存为副本")) { session.finishComparison(keep: false) }.mochiSecondaryControl()
                    if let row = session.plan?.items.first(where: { $0.id == session.differenceID }), let update = row.update {
                        Button(tr("采用所选差异（\(update.selected.count)）")) { session.finishComparison(keep: true) }
                            .keyboardShortcut(.defaultAction).buttonStyle(MochiButtonStyle())
                    }
                }
            case .delivering:
                Button(tr("停止后续投递")) { session.stop() }.buttonStyle(MochiButtonStyle()).disabled(session.stopped)
            case .done:
                Button(tr("完成")) { session.close() }.keyboardShortcut(.defaultAction).buttonStyle(MochiButtonStyle())
            }
        }.padding(.horizontal, 16).padding(.vertical, 14)
    }

    private func item(_ row: DropReviewItem, plan: UploadPreflight) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Toggle(isOn: Binding(get: { row.selected }, set: { session.setSelected($0, for: row.id) })) {
                Text(row.source.lastPathComponent)
            }
            .labelsHidden().accessibilityLabel(tr("投递 ") + row.source.lastPathComponent)
            .toggleStyle(.checkbox).disabled(!row.canSelect).padding(.top, 6)
            FileGlyph(name: row.source.lastPathComponent, directory: row.isDirectory, side: 32)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(row.source.lastPathComponent).font(.body.weight(.semibold))
                        .foregroundStyle(Workbench.ink).lineLimit(2).truncationMode(.middle)
                        .help(row.source.lastPathComponent)
                        .onTapGesture {
                            if row.canSelect { session.setSelected(!row.selected, for: row.id) }
                        }
                    Spacer(minLength: 3)
                    if row.canSelect || row.bytes > 0 {
                        Text(row.isDirectory ? tr("\(row.fileCount) 个文件") : WorkspaceFormat.bytes(row.bytes))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                    }
                }
                if !row.warnings.isEmpty {
                    Label(row.warnings.joined(separator: tr("  ·  ")), systemImage: "exclamationmark.circle")
                        .font(Workbench.note).foregroundStyle(Workbench.warning).fixedSize(horizontal: false, vertical: true)
                }
                if !row.tempFiles.isEmpty, row.isDirectory, row.update == nil, row.selected {
                    Toggle(tr("仅在投递副本中排除临时文件"), isOn: Binding(get: { row.omitTemporary }, set: { session.omitTemporary($0, for: row.id) }))
                        .toggleStyle(.checkbox).font(Workbench.note)
                        .help(row.tempFiles.sorted().prefix(15).joined(separator: "\n"))
                }
                if let name = row.existingFolderName, row.canSelect {
                    Button(row.update == nil ? tr("比较并更新已有文件夹…") : tr("查看投递差异…")) { session.showDifferences(row.id) }
                        .buttonStyle(.link)
                    if let update = row.update {
                        Text(tr("更新“") + name + tr("” · 已选 \(update.selected.count) 项")).font(.caption).foregroundStyle(.secondary)
                        if let problem = plan.nameProblem(for: row) {
                            Label(problem, systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if row.selected && row.canSelect && row.update == nil {
                    HStack(spacing: 7) {
                        Text(tr("存为")).font(.caption).foregroundStyle(.secondary)
                        TextField(tr("云端名称"), text: Binding(get: { row.name }, set: { session.setName($0, for: row.id) }))
                            .textFieldStyle(.roundedBorder).accessibilityLabel(tr("云端名称，") + row.source.lastPathComponent)
                    }
                    if let message = plan.nameProblem(for: row) ?? row.notice {
                        Label(message, systemImage: "info.circle").font(.caption)
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if !row.renames.isEmpty {
                        DisclosureGroup(tr("查看 \(row.renames.count) 处子项名称调整")) {
                            ForEach(row.renames.keys.sorted(), id: \.self) { path in
                                Text(path + " → " + row.mapped(path)).textSelection(.enabled)
                            }
                        }.font(Workbench.note)
                    }
                }
                if let first = row.issues.first {
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(row.issues) { issue in
                                HStack {
                                    let prefixCount = row.source.deletingLastPathComponent().pathComponents.count
                                    Text(issue.file.pathComponents.dropFirst(prefixCount).joined(separator: "/") + tr(" · ") + issue.reason)
                                        .font(.caption).textSelection(.enabled)
                                    Spacer()
                                    Button(tr("定位")) { NSWorkspace.shared.activateFileViewerSelecting([issue.file]) }
                                        .controlSize(.small).buttonStyle(MochiButtonStyle())
                                }
                            }
                            if row.additionalIssueCount > 0 { Text(tr("另有 \(row.additionalIssueCount) 个问题。")).font(.caption) }
                        }
                    } label: {
                        Text(tr("跳过此项 · ") + first.reason).font(.caption)
                            .foregroundStyle(Workbench.ink).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.vertical, 10)
    }
}
