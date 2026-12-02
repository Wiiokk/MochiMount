import AppKit
import SwiftUI

@MainActor
final class DropPreflightPresenter: NSObject, NSWindowDelegate, ObservableObject {
    enum Phase { case scanning, review, delivering, done }

    private static var active: [ObjectIdentifier: DropPreflightPresenter] = [:]
    @Published private(set) var phase = Phase.scanning
    @Published private(set) var stopped = false
    @Published var plan: UploadPreflight?
    @Published private(set) var detail = ""
    @Published private(set) var delivered: [URL] = []
    @Published private(set) var errors: [String] = []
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
        guard !sources.isEmpty else { return }
        let session = DropPreflightPresenter(sources: sources, destination: destination, domainRoot: domainRoot,
                                             account: account, workspace: workspace)
        active[ObjectIdentifier(session)] = session
        session.open()
    }

    private func open() {
        let controller = NSHostingController(rootView: UploadPreflightReview(session: self))
        let window = NSWindow(contentViewController: controller)
        window.title = "投递前检查"
        window.setContentSize(.init(width: 620, height: 486))
        window.minSize = .init(width: 460, height: 335)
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
                plan = try await UploadPreflight.inspect(sources: sources, destination: destination, root: domainRoot, endpoint: endpoint)
                try Task.checkCancellation()
                phase = .review
            } catch {
                detail = error is CancellationError ? "检查已取消。" : error.localizedDescription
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

    func deliver() {
        guard phase == .review, let plan else { return }
        let selected = plan.items.filter { $0.selected && $0.canSelect }
        guard !selected.isEmpty, selected.allSatisfy({ plan.nameProblem(for: $0) == nil }) else { return }
        phase = .delivering
        task = Task {
            do {
                try await workspace.validateDropDomain(account: account, root: domainRoot)
                for (index, row) in selected.enumerated() {
                    try Task.checkCancellation()
                    detail = "正在准备 \(index + 1)/\(selected.count) · \(row.name)"
                    do {
                        let url = try await plan.deliver(row) { [self] in
                            try await workspace.validateDropDomain(account: account, root: domainRoot)
                        }
                        delivered.append(url)
                    } catch is CancellationError { throw CancellationError() }
                    catch { errors.append("\(row.name) · \(error.localizedDescription)") }
                }
                detail = "已交给访达同步 \(delivered.count) 项"
                let excluded = plan.items.count - selected.count
                if excluded > 0 { detail += "，跳过 \(excluded) 项" }
                if !errors.isEmpty { detail += "，失败 \(errors.count) 项" }
            } catch {
                detail = error is CancellationError ? "已停止。已交给访达同步 \(delivered.count) 项。" : error.localizedDescription
            }
            workspace.refreshFinderActivity()
            phase = .done
            finishTask()
        }
    }
}

private struct UploadPreflightReview: View {
    @ObservedObject var session: DropPreflightPresenter
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var folders: [String] {
        ["123云盘"] + session.destination.standardizedFileURL.pathComponents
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
            .background(Workbench.inset)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(stroke, lineWidth: contrast == .increased ? 1.5 : 0.7).allowsHitTesting(false) }
            .background(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 11).fill(Workbench.inset)
                    .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(stroke, lineWidth: 0.7) }
                    .padding(.horizontal, 3).offset(y: 3).accessibilityHidden(true)
            }
            .shadow(color: .black.opacity(scheme == .dark ? 0.22 : 0.07), radius: 3, y: 2)
            .padding(.horizontal, 15).padding(.top, 14)
            controls
        }
        .background(Workbench.background)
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
                Text("投递到").font(.caption).foregroundStyle(.secondary)
                Text(folders.last ?? "123云盘").font(.system(size: 20, weight: .semibold))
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
                let bytes = plan.items.reduce(Int64(0)) { $0 + $1.bytes }
                VStack(alignment: .trailing, spacing: 4) {
                    Text("已检查 \(plan.items.count) 项").font(.callout.weight(.medium))
                    Text(WorkspaceFormat.bytes(bytes)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }.accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(Workbench.sand.opacity(scheme == .dark ? 0.28 : 0.34))
    }

    @ViewBuilder private var phaseContent: some View {
        switch session.phase {
        case .scanning, .delivering:
            VStack(spacing: 12) {
                ProgressView().controlSize(.regular)
                Text(session.phase == .scanning ? "正在检查所选文件…" : session.detail).lineLimit(2)
                if session.stopped { Text("正在结束当前文件操作…").font(.caption).foregroundStyle(.secondary) }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        case .review:
            if let plan = session.plan {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(plan.items) { row in
                            item(row, plan: plan)
                            if row.id != plan.items.last?.id { Divider() }
                        }
                    }.padding(.horizontal, 16)
                }
            }
        case .done:
            VStack(alignment: .leading, spacing: 11) {
                let success = !session.delivered.isEmpty && session.errors.isEmpty
                Label(session.detail, systemImage: success ? "checkmark.seal.fill" : "info.circle")
                    .font(.headline).foregroundStyle(success ? Workbench.verified : Workbench.ink).textSelection(.enabled)
                if !session.delivered.isEmpty {
                    Text("云端确认结果可在传输队列查看。").foregroundStyle(.secondary)
                    Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting(session.delivered) }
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
                    Label("跳过 \(skipped) 项", systemImage: "minus.circle")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            switch session.phase {
            case .scanning, .review:
                Button("取消") { session.close() }.keyboardShortcut(.cancelAction)
                    .buttonStyle(.plain).padding(.horizontal, 7)
                if let plan = session.plan, session.phase == .review {
                    let selected = plan.items.filter { $0.canSelect && $0.selected }
                    Button { session.deliver() } label: { Label("投递 \(selected.count) 项", systemImage: "tray.and.arrow.down") }
                        .keyboardShortcut(.defaultAction).buttonStyle(MochiButtonStyle())
                        .disabled(selected.isEmpty || selected.contains { plan.nameProblem(for: $0) != nil })
                }
            case .delivering:
                Button("停止后续投递") { session.stop() }.buttonStyle(MochiButtonStyle()).disabled(session.stopped)
            case .done:
                Button("完成") { session.close() }.keyboardShortcut(.defaultAction).buttonStyle(MochiButtonStyle())
            }
        }.padding(.horizontal, 18).padding(.vertical, 13)
    }

    private func item(_ row: DropReviewItem, plan: UploadPreflight) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Toggle(isOn: Binding(get: { row.selected }, set: { session.setSelected($0, for: row.id) })) {
                Text(row.source.lastPathComponent)
            }
            .labelsHidden().accessibilityLabel("投递 " + row.source.lastPathComponent)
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
                        Text(row.isDirectory ? "\(row.fileCount) 个文件" : WorkspaceFormat.bytes(row.bytes))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                if row.selected && row.canSelect {
                    HStack(spacing: 7) {
                        Text("存为").font(.caption).foregroundStyle(.secondary)
                        TextField("云端名称", text: Binding(get: { row.name }, set: { session.setName($0, for: row.id) }))
                            .textFieldStyle(.roundedBorder).accessibilityLabel("云端名称，" + row.source.lastPathComponent)
                    }
                    if let message = plan.nameProblem(for: row) ?? row.notice {
                        Label(message, systemImage: "info.circle").font(.caption)
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let first = row.issues.first {
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(row.issues) { issue in
                                HStack {
                                    let prefixCount = row.source.deletingLastPathComponent().pathComponents.count
                                    Text(issue.file.pathComponents.dropFirst(prefixCount).joined(separator: "/") + " · " + issue.reason)
                                        .font(.caption).textSelection(.enabled)
                                    Spacer()
                                    Button("定位") { NSWorkspace.shared.activateFileViewerSelecting([issue.file]) }
                                        .controlSize(.small).buttonStyle(MochiButtonStyle())
                                }
                            }
                            if row.additionalIssueCount > 0 { Text("另有 \(row.additionalIssueCount) 个问题。").font(.caption) }
                        }
                    } label: {
                        Text("跳过此项 · " + first.reason).font(.caption)
                            .foregroundStyle(Workbench.ink).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.vertical, 10)
    }
}
