import AppKit
import SwiftUI

private enum TransferFilter: String, CaseIterable, Identifiable {
    case all = "全部", active = "未结束", finished = "已完成", attention = "失败或取消"
    var id: Self { self }

    func includes(_ job: CloudTransferItem) -> Bool {
        switch self {
        case .all: true
        case .active: job.state == .running || job.state == .queued || job.state == .paused
        case .finished: job.state == .succeeded
        case .attention: job.state == .failed || job.state == .cancelled
        }
    }
}

enum TransferReadout {
    static let downloadColor = Color(nsColor: NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
            return NSColor(srgbRed: 0.50, green: 0.77, blue: 0.77, alpha: 1)
        }
        return NSColor(srgbRed: 0.17, green: 0.39, blue: 0.40, alpha: 1)
    })

    static func tint(_ job: CloudTransferItem) -> Color {
        job.isUpload ? Workbench.accent : downloadColor
    }

    static func fraction(_ job: CloudTransferItem) -> Double? {
        guard !job.awaitingReceipt, let total = job.totalBytes, total > 0 else { return nil }
        return min(1, max(0, Double(job.bytesDone) / Double(total)))
    }

    static func rate(_ value: Double?) -> String? {
        guard let value, value.isFinite, value >= 0, value < Double(Int64.max) else { return nil }
        return WorkspaceFormat.bytes(Int64(value.rounded(.down))) + "/s"
    }

    static func eta(_ value: Double?) -> String? {
        guard let value, value.isFinite, value >= 0, value <= 365 * 86_400 else { return nil }
        let seconds = Int(value.rounded(.up))
        if seconds >= 3600 { return String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60) }
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    static func label(_ job: CloudTransferItem) -> String {
        switch job.state {
        case .running:
            if job.awaitingReceipt { return job.message.contains("回读") || job.message.contains("校验") ? "回读校验中" : "等待服务端确认" }
            if fraction(job) == 1 { return job.isUpload ? "等待服务端确认" : "正在完成下载" }
            return job.isUpload ? "正在上传" : "正在下载"
        case .queued:
            if let date = job.notBefore, date > Date() { return (job.frozen == true ? "已锁定 · " : "定时 · ") + date.formatted(date: .omitted, time: .shortened) }
            return "等待中"
        case .paused: return "已暂停"
        case .succeeded: return job.reviewTitle ?? (job.isFolderTransfer ? "文件夹已处理" : "已完成")
        case .failed: return job.isUpload ? "上传失败" : "下载失败"
        case .cancelled: return "已取消"
        }
    }
}

private struct DirectionLabel: View {
    let upload: Bool
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: upload ? "arrow.up" : "arrow.down")
            Text(verbatim: upload ? "UP" : "DOWN")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
        }
        .font(.system(size: 10, weight: .semibold))
        .foregroundStyle(upload ? Workbench.accent : TransferReadout.downloadColor)
        .accessibilityElement(children: .ignore).accessibilityLabel(upload ? "上传" : "下载")
    }
}

private struct FilledFraction: Shape {
    var fraction: Double
    var animatableData: Double {
        get { fraction }
        set { fraction = newValue }
    }

    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: rect.minY, width: rect.width * min(1, max(0, fraction)), height: rect.height))
    }
}

private struct ByteTrack: View {
    let fraction: Double?
    let running: Bool
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Group {
            if let fraction {
                ZStack(alignment: .leading) {
                    Rectangle().fill(.primary.opacity(contrast == .increased ? 0.26 : 0.13))
                    FilledFraction(fraction: fraction).fill(color)
                        .animation(reduceMotion ? nil : .linear(duration: 0.13), value: fraction)
                    Canvas { context, size in
                        guard size.width >= 85 else { return }
                        let steps = size.width > 280 ? 20 : 8
                        for mark in 1..<steps {
                            let x = (size.width * CGFloat(mark) / CGFloat(steps)).rounded()
                            let major = mark.isMultiple(of: steps / 4)
                            let height = major ? size.height : size.height * 0.4
                            let tick = CGRect(x: x, y: size.height - height, width: 1, height: height)
                            context.fill(Path(tick), with: .color(Workbench.inset.opacity(major ? 0.8 : 0.55)))
                        }
                    }
                }
                .clipShape(Capsule())
                .overlay(Capsule().strokeBorder(.primary.opacity(contrast == .increased ? 0.5 : 0.15), lineWidth: 0.5))
            } else if running && !reduceMotion {
                ProgressView().progressViewStyle(.linear).tint(color)
            } else {
                Capsule().fill(.quaternary)
            }
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }
}

private enum InstrumentInk {
    static let upload = Color(red: 1, green: 0.79, blue: 0.48)
    static let download = Color(red: 0.57, green: 0.88, blue: 0.83)
    static let label = Color(white: 0.83)
    static let screen = Color(red: 0.12, green: 0.145, blue: 0.145)
}

private struct ThroughputHistory: View {
    let uploads: [Double?]
    let downloads: [Double?]
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let peak = (uploads + downloads).compactMap { $0 }.filter { $0.isFinite && $0 >= 0 }.max()
        let scale = max(1, peak ?? 1)
        VStack(spacing: 3) {
            Canvas { context, size in
                let plot = CGRect(origin: .zero, size: size).insetBy(dx: 3, dy: 4)
                var grid = Path()
                for i in 0...6 {
                    let x = plot.minX + plot.width * CGFloat(i) / 6
                    grid.move(to: CGPoint(x: x, y: plot.minY))
                    grid.addLine(to: CGPoint(x: x, y: plot.maxY))
                }
                for i in 0...2 {
                    let y = plot.minY + plot.height * CGFloat(i) / 2
                    grid.move(to: CGPoint(x: plot.minX, y: y))
                    grid.addLine(to: CGPoint(x: plot.maxX, y: y))
                }
                context.stroke(grid, with: .color(.white.opacity(contrast == .increased ? 0.32 : 0.14)), lineWidth: 0.5)
                trace(uploads, upload: true, scale: scale, in: plot, context: context)
                trace(downloads, upload: false, scale: scale, in: plot, context: context)
            }
            HStack {
                Text("30 秒前")
                Spacer()
                Text("现在")
            }
            .font(Workbench.meta.monospacedDigit()).foregroundStyle(InstrumentInk.label)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("近 30 秒传输速率")
        .accessibilityValue("上传峰值 " + peakDescription(uploads) + "，下载峰值 " + peakDescription(downloads))
        .help("近 30 秒 · 上传实线、下载虚线" + (peak.flatMap(TransferReadout.rate).map { " · 峰值 " + $0 } ?? ""))
    }

    private func peakDescription(_ samples: [Double?]) -> String {
        samples.compactMap { $0 }.filter { $0.isFinite && $0 >= 0 }.max().flatMap(TransferReadout.rate) ?? "暂无采样"
    }

    private func trace(_ samples: [Double?], upload: Bool, scale: Double, in plot: CGRect, context: GraphicsContext) {
        let slots = samples.suffix(30)
        let ink = upload ? InstrumentInk.upload : InstrumentInk.download
        let style = StrokeStyle(lineWidth: contrast == .increased ? 2.2 : 1.6, lineCap: .round,
                                lineJoin: .round, dash: upload ? [] : [3.5, 3])
        var line = Path()
        var previous: CGPoint?
        for (index, sample) in slots.enumerated() {
            guard let sample, sample.isFinite, sample >= 0 else {
                previous = nil
                continue
            }
            let x = plot.minX + CGFloat(30 - slots.count + index) * plot.width / 29
            let y = plot.maxY - CGFloat(min(1, sample / scale)) * plot.height
            let point = CGPoint(x: x, y: y)
            if previous == nil {
                line.move(to: point)
                context.fill(Path(ellipseIn: CGRect(x: x - 1, y: y - 1, width: 2, height: 2)), with: .color(ink))
            } else { line.addLine(to: point) }
            previous = point
        }
        context.stroke(line, with: .color(ink), style: style)
        if let latest = previous {
            let marker = CGRect(x: latest.x - 2, y: latest.y - 2, width: 4, height: 4)
            context.fill(upload ? Path(ellipseIn: marker) : Path(marker), with: .color(ink))
        }
    }
}

struct TransferInstrument: View {
    let jobs: [CloudTransferItem]
    let uploads: [Double?]
    let downloads: [Double?]
    let showsChart: Bool
    let compact: Bool
    var narrow = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var flat

    var body: some View {
        let dark = scheme == .dark
        let rim = RoundedRectangle(cornerRadius: 15, style: .continuous)
        let lens = RoundedRectangle(cornerRadius: 11, style: .continuous)
        HStack(spacing: 0) {
            channel(upload: true)
            seam
            channel(upload: false)
            if showsChart && !compact {
                seam
                ThroughputHistory(uploads: uploads, downloads: downloads)
                    .frame(maxWidth: .infinity).frame(height: 51).padding(.horizontal, 15)
            }
        }
        .padding(.vertical, compact ? 7 : 11)
        .foregroundStyle(Color.white)
        .background {
            if flat {
                lens.fill(InstrumentInk.screen)
            } else {
                lens.fill(LinearGradient(colors: [Color(red: 0.20, green: 0.225, blue: 0.22), InstrumentInk.screen],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
            }
        }
        .overlay(lens.strokeBorder(.black.opacity(0.7), lineWidth: 1))
        .padding(3)
        .background {
            if flat { rim.fill(dark ? Color(white: 0.29) : Color(white: 0.76)) }
            else {
                rim.fill(LinearGradient(colors: dark ? [Color(white: 0.35), Color(white: 0.20)] :
                                             [Color(white: 0.94), Color(white: 0.75)],
                                        startPoint: .top, endPoint: .bottom))
            }
        }
        .overlay(rim.strokeBorder(dark ? .white.opacity(contrast == .increased ? 0.6 : 0.18) :
                                    .black.opacity(contrast == .increased ? 0.6 : 0.22), lineWidth: 0.75))
    }

    private var seam: some View {
        Rectangle().fill(.white.opacity(contrast == .increased ? 0.38 : 0.17)).frame(width: 1, height: compact ? 18 : 41)
            .accessibilityHidden(true)
    }

    @ViewBuilder private func channel(upload: Bool) -> some View {
        let active = jobs.filter { $0.state == .running && $0.isUpload == upload }
        let samples = active.compactMap(\.speedBytesPerSecond)
        let complete = !active.isEmpty && samples.count == active.count && samples.allSatisfy { $0.isFinite && $0 >= 0 }
        let speed = complete ? TransferReadout.rate(samples.reduce(0, +)) : nil
        let parts = speed?.split(separator: " ", maxSplits: 1)
        let ink = upload ? InstrumentInk.upload : InstrumentInk.download
        if compact {
            HStack(spacing: 8) {
                Label(upload ? "上传" : "下载", systemImage: upload ? "arrow.up.right" : "arrow.down.left")
                    .font(Workbench.note.weight(.semibold)).foregroundStyle(ink)
                Spacer(minLength: 4)
                Text(speed ?? (active.isEmpty ? "空闲" : "正在计速…"))
                    .font(Workbench.note.monospacedDigit()).foregroundStyle(InstrumentInk.label)
            }
            .padding(.horizontal, 16).frame(maxWidth: .infinity).accessibilityElement(children: .combine)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Image(systemName: upload ? "arrow.up.right" : "arrow.down.left").font(.caption.bold())
                    Text(narrow ? (upload ? "上传" : "下载") : (upload ? "上传速率" : "下载速率")).font(Workbench.note.weight(.semibold))
                    Spacer(minLength: 3)
                    Text(active.isEmpty ? "空闲" : "\(active.count) 项")
                        .font(Workbench.meta.monospacedDigit()).foregroundStyle(InstrumentInk.label)
                }
                .lineLimit(1).minimumScaleFactor(0.8).foregroundStyle(ink)
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(verbatim: parts?.first.map(String.init) ?? "—")
                        .font(.system(size: narrow ? 21 : 27, weight: .medium, design: .monospaced))
                    if let parts, parts.count == 2 {
                        Text(verbatim: String(parts[1])).font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(ink)
                    }
                }.lineLimit(1).minimumScaleFactor(0.72)
            }
            .padding(.horizontal, narrow ? 10 : 15)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
    }
}

private struct TransferTelemetryLabel: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: value)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(.primary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A single file's transfer progress, shared by the volume overview and the transfer inspector.
struct TransferMeter: View {
    let job: CloudTransferItem
    var compact: Bool = false

    private var fraction: Double? { TransferReadout.fraction(job) }
    private var bytes: String {
        let done = WorkspaceFormat.bytes(max(0, job.bytesDone))
        return job.totalBytes.map { done + " / " + WorkspaceFormat.bytes($0) } ?? done
    }
    private var percentage: String? { fraction.map { "\(Int(($0 * 100).rounded(.down)))%" } }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 5 : 9) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                DirectionLabel(upload: job.isUpload)
                if !compact {
                    Text(TransferReadout.label(job)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 3)
                if let percentage {
                    Text(verbatim: percentage).font(.system(size: compact ? 13 : 20, weight: .medium, design: .monospaced))
                        .foregroundStyle(TransferReadout.tint(job))
                }
            }
            ByteTrack(fraction: fraction, running: job.state == .running, color: TransferReadout.tint(job)).id(job.id)
            if compact {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        Text(verbatim: bytes)
                        if let rate { Text(verbatim: rate) }
                    }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: bytes)
                        if let rate { Text(verbatim: rate) }
                    }
                }
                .font(Workbench.meta.monospacedDigit()).foregroundStyle(Workbench.stone)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 30) { telemetry }
                        .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 6) { telemetry }
                }
                .padding(.top, 2)
            }
        }
        .accessibilityElement(children: .combine)
        .help(exactByteCount)
    }

    private var exactByteCount: String {
        let done = max(0, job.bytesDone).formatted()
        if let total = job.totalBytes, total >= 0 {
            return "\(done) / \(total.formatted()) 字节"
        }
        return "\(done) 字节"
    }

    private var rate: String? {
        job.state == .running ? TransferReadout.rate(job.speedBytesPerSecond) : nil
    }

    @ViewBuilder private var telemetry: some View {
        let unitLabel = job.isUpload ? "已发送" : "已接收"
        TransferTelemetryLabel(title: job.totalBytes == nil ? unitLabel : unitLabel + " / 总量", value: bytes)
        if let rate { TransferTelemetryLabel(title: "传输速率", value: rate) }
        if job.state == .running, let eta = TransferReadout.eta(job.estimatedSecondsRemaining) {
            TransferTelemetryLabel(title: "预计剩余", value: eta)
        }
    }
}

@MainActor private final class QueueViewState: ObservableObject {
    @Published var filter = TransferFilter.all
    @Published var selectedID: UUID?
    @Published var renaming: CloudTransferItem?
    @Published var removal: CloudTransferItem?
    @Published var clearingCompleted = false
    @Published var batch: UploadBatch?
    @Published var newName = ""
    @Published var showingMessage = false
    @Published var revealSelection: UUID?
}

@MainActor struct TransfersPane: View {
    @ObservedObject var workspace: WorkspaceModel
    let readOnly: Bool
    let showFiles: () -> Void
    @ViewState private var review = false
    @StateObject private var local = QueueViewState()

    private var visible: [CloudTransferItem] { workspace.jobs.filter(local.filter.includes) }
    private var selected: CloudTransferItem? { visible.first { $0.id == local.selectedID } }
    private var completedCount: Int { workspace.jobs.filter { $0.state == .succeeded || $0.state == .cancelled }.count }

    var body: some View {
        GeometryReader { size in
            VStack(alignment: .leading, spacing: 0) {
                QueueMessage(workspace: workspace)
                if workspace.preparingSnapshot || !workspace.schedulingNote.isEmpty {
                    Label(workspace.preparingSnapshot ? "正在校验并锁定所选版本…" : workspace.schedulingNote, systemImage: "clock")
                        .font(Workbench.note).foregroundStyle(Workbench.stone).padding(12)
                }
                if workspace.activeTransferCount > 0 {
                    TransferInstrument(jobs: workspace.jobs, uploads: workspace.uploadRateHistory,
                                       downloads: workspace.downloadRateHistory, showsChart: size.size.width >= 650,
                                       compact: size.size.height < 600)
                        .padding(.horizontal, 16).padding(.top, 12)
                        .transition(.opacity)
                }
                VStack(alignment: .leading, spacing: 0) {
                    if let batch = workspace.uploadBatches.first {
                        HStack(spacing: 10) {
                            Image(systemName: batch.needsAttentionCount > 0 ? "exclamationmark.icloud" : "square.stack.3d.up")
                                .foregroundStyle(batch.needsAttentionCount > 0 ? Workbench.warning : Workbench.stone)
                            Text((batch.origin == .finder ? "访达已上报 · " : "") + batch.summary).font(Workbench.note.monospacedDigit()).lineLimit(1).help(batch.summary)
                            Spacer(minLength: 5)
                            if !workspace.reviewIDs.isEmpty { Button("待核对 \(workspace.reviewIDs.count)") { review = true }.mochiSecondaryControl() }
                            Button("上传批次…") { local.batch = batch }.mochiSecondaryControl()
                        }
                        .mochiListToolbar()
                        Divider().mochiTrayEdge()
                    }
                    HStack {
                        Picker("筛选传输", selection: $local.filter) {
                            ForEach(TransferFilter.allCases) { Text($0.rawValue).tag($0) }
                        }.pickerStyle(.segmented).labelsHidden().fixedSize()
                        Spacer()
                        Menu {
                            if !workspace.unsettled.isEmpty {
                                if NetworkPolicy.shared.finishing {
                                    Button("取消完成动作") { NetworkPolicy.shared.finishing = false }
                                } else {
                                    Button("传输完成后退出") { NotificationCenter.default.post(name: .init("MochiMountFinishBatch"), object: "quit") }
                                    Button("传输完成后请求 Mac 睡眠") { NotificationCenter.default.post(name: .init("MochiMountFinishBatch"), object: "sleep") }
                                }
                                Divider()
                            }
                            Button("整包核对…") { DeliveryDesk.show(workspace: workspace) }
                            Button("查看待核对的回执…") { review = true }
                            Button(workspace.hasPanelPause ? "继续应用传输" : "暂停应用传输") { workspace.togglePanelPause() }
                                .disabled(!workspace.hasPanelPause && !workspace.jobs.contains { $0.canPause && !$0.awaitingReceipt })
                        } label: { Image(systemName: "ellipsis.circle") }
                        .fixedSize().menuStyle(.borderlessButton).help("整包核对与批量操作")
                        Button(size.size.width >= 640 ? "清理已结束任务…" : "清理记录…") { local.clearingCompleted = true }
                            .mochiSecondaryControl()
                            .disabled(completedCount == 0)
                            .help("移除已成功和已取消的记录，保留失败记录")
                        Button(action: showFiles) {
                            Label(size.size.width >= 640 ? "选择上传位置" : "上传位置", systemImage: "folder")
                                .lineLimit(1).fixedSize()
                        }
                        .help("在应用文件浏览器中选择目录").disabled(readOnly)
                    }
                    .mochiListToolbar()
                    Divider().mochiTrayEdge()
                    if visible.isEmpty {
                        WorkspacePlaceholder(symbol: "arrow.up.arrow.down",
                                             title: workspace.jobs.isEmpty ? "还没有传输记录" : "没有符合筛选条件的传输",
                                             detail: workspace.jobs.isEmpty ? "向访达中的“123云盘”拷入文件，或打开尚未下载的云端文件，可在此查看进度。" : "") { EmptyView() }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        queueList(spacious: size.size.width > 675)
                        if let selected {
                            Divider().mochiTrayEdge()
                            details(selected, compact: size.size.height < 600).id(selected.id).transition(.opacity)
                                .padding(.horizontal, 16).padding(.vertical, 10)
                                .background(Workbench.background)
                        }
                    }
                    Divider().mochiTrayEdge()
                    HStack(spacing: 7) {
                        Text("\(workspace.activeTransferCount) 项传输中")
                        Text("·")
                        Text("\(workspace.jobs.filter { $0.state == .queued }.count) 项等待")
                        let paused = workspace.jobs.filter { $0.state == .paused }.count
                        if paused > 0 {
                            Text("·")
                            Text("\(paused) 项已暂停")
                        }
                        Spacer()
                        Text("\(workspace.jobs.count) 条记录")
                    }.font(Workbench.meta.monospacedDigit()).foregroundStyle(Workbench.stone)
                        .padding(.horizontal, 18).padding(.vertical, 7)
                }
                .mochiCollectionTray()
            }
        }
        .mochiFeedback(local.selectedID)
        .mochiFeedback(workspace.activeTransferCount > 0)
        .sheet(isPresented: $review) { ReviewQueue(workspace: workspace) }
        .onChange(of: local.selectedID) { _, _ in local.showingMessage = false }
        .onAppear { focusRequestedTransfer() }
        .onChange(of: workspace.requestedUploadBatchID, initial: true) { _, id in
            guard let id, let batch = workspace.uploadBatches.first(where: { $0.id == id }) else { return }
            local.batch = batch
            workspace.requestedUploadBatchID = nil
        }
        .sheet(item: $local.batch) { batch in UploadBatchSheet(workspace: workspace, batch: batch) }
        .onChange(of: workspace.requestedTransferID) { _, _ in focusRequestedTransfer() }
        .onChange(of: visible.map(\.id), initial: true) { _, ids in
            if let id = local.selectedID, ids.contains(id) { return }
            local.selectedID = visible.first(where: { $0.state == .running })?.id ?? ids.first
        }
        .alert("删除这条传输记录？", isPresented: Binding(get: { local.removal != nil }, set: { if !$0 { local.removal = nil } }), presenting: local.removal) { job in
            Button("取消", role: .cancel) {}
            Button("删除记录", role: .destructive) {
                guard workspace.jobs.contains(where: { $0.id == job.id && $0.date == job.date && $0.canRemoveRecord }) else { return }
                workspace.removeRecord(job.id)
            }
        } message: { job in
            Text("“\(job.name)”将从传输队列移除。本地文件和云端文件都会保留。")
        }
        .alert("清理已结束的传输记录？", isPresented: $local.clearingCompleted) {
            Button("取消", role: .cancel) {}
            Button("清理记录", role: .destructive) { workspace.clearCompletedTransfers() }
        } message: {
            Text("将从当前连接移除 \(completedCount) 条成功或已取消的记录。失败记录、尚未结束的任务及本地与云端文件都会保留。")
        }
        .sheet(item: $local.renaming) { job in
            VStack(alignment: .leading, spacing: 14) {
                Text("更名后重新上传").font(.headline)
                Text("已有的云端文件会保留。").font(.callout).foregroundStyle(.secondary)
                TextField("新的云端文件名", text: $local.newName).textFieldStyle(.roundedBorder)
                HStack {
                    Spacer()
                    Button("取消") { local.renaming = nil }.keyboardShortcut(.cancelAction)
                    Button("重新上传") {
                        local.renaming = nil
                        workspace.retry(job.id, as: local.newName)
                    }.keyboardShortcut(.defaultAction)
                    .disabled(readOnly || local.newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.padding(20).frame(width: 360).buttonStyle(MochiButtonStyle())
        }
    }

    private func queueList(spacious: Bool) -> some View {
        ScrollViewReader { proxy in
            List(visible, selection: $local.selectedID) { job in
                row(job, spacious: spacious)
                    .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                    .tag(job.id).id(job.id)
                    .modifier(QueueDrag(workspace: workspace, job: job))
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .onChange(of: local.revealSelection, initial: true) { _, request in
                guard let request else { return }
                proxy.scrollTo(request, anchor: .center)
                local.revealSelection = nil
            }
            .contextMenu(forSelectionType: UUID.self) { ids in
                if let id = ids.first, let job = visible.first(where: { $0.id == id }) {
                    actions(for: job, inMenu: true)
                }
            }
            .onDeleteCommand {
                if let selected, selected.canRemoveRecord { local.removal = selected }
            }
        }
    }

    private func row(_ job: CloudTransferItem, spacious: Bool) -> some View {
        let fraction = TransferReadout.fraction(job)
        return HStack(spacing: 10) {
            DirectionLabel(upload: job.isUpload).frame(width: 46, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                Text(job.name).font(Workbench.label).lineLimit(1).truncationMode(.middle).help(job.name)
                let source = job.isFinder ? "访达" : "MochiMount"
                Text(source + " · " + WorkspaceFormat.tableDate(job.date))
                    .font(Workbench.meta.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if job.state == .running || job.state == .paused {
                VStack(alignment: .trailing, spacing: 5) {
                    HStack(spacing: 4) {
                        if job.state == .paused {
                            Image(systemName: "pause.fill").font(.caption2).accessibilityLabel("已暂停")
                            if spacious || fraction == nil { Text("已暂停").font(.caption) }
                        }
                        if let fraction {
                            Text(verbatim: "\(Int((fraction * 100).rounded(.down)))%")
                                .font(.caption.weight(.semibold).monospacedDigit())
                        } else if job.state == .running {
                            Text("传输中").font(.caption)
                        }
                        Spacer(minLength: 2)
                        if spacious, job.state == .running, let rate = TransferReadout.rate(job.speedBytesPerSecond) {
                            Text(verbatim: rate).font(Workbench.meta.monospacedDigit()).foregroundStyle(Workbench.stone)
                        }
                    }
                    ByteTrack(fraction: fraction, running: job.state == .running,
                              color: TransferReadout.tint(job).opacity(job.state == .paused ? 0.62 : 1))
                }.frame(width: spacious ? 147 : 70)
            } else {
                let evidence = workspace.uploadStatus(for: job)
                let warning = job.needsFileReview || evidence?.needsAttention == true
                let symbol = evidence == nil ? statusSymbol(job.state) : "checkmark.icloud"
                let tint: Color = job.state == .failed || warning ? Workbench.warning :
                    (evidence != nil ? Workbench.verified : Workbench.stone)
                Label(rowTitle(job, evidence: evidence), systemImage: warning ? "exclamationmark.icloud" : symbol)
                    .font(Workbench.note).foregroundStyle(local.selectedID == job.id ? Color.primary : tint)
                    .lineLimit(1).fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.vertical, 3).contentShape(Rectangle())
    }

    private func statusSymbol(_ state: CloudTransferState) -> String {
        switch state {
        case .succeeded: "checkmark"
        case .failed: "exclamationmark.circle"
        case .queued: "clock"
        case .paused: "pause.fill"
        case .cancelled: "xmark"
        case .running: "arrow.left.arrow.right"
        }
    }

    private func rowTitle(_ job: CloudTransferItem, evidence: UploadStatus?) -> String {
        if let evidence, evidence.needsAttention { return evidence.title }
        return job.reviewTitle ?? evidence?.title ?? TransferReadout.label(job)
    }

    private func details(_ job: CloudTransferItem, compact: Bool) -> some View {
        let evidence = workspace.uploadStatus(for: job)
        let note = instruction(for: job)
        return VStack(alignment: .leading, spacing: compact ? 5 : 7) {
            HStack(spacing: 9) {
                FileGlyph(name: job.name, directory: job.isFolderTransfer, side: 25)
                VStack(alignment: .leading, spacing: 3) {
                    Text(job.name).font(Workbench.label).lineLimit(1).truncationMode(.middle).help(job.name)
                    if let evidence {
                        let text = evidence.title + " · " + WorkspaceFormat.date(evidence.date)
                        Text(text).font(Workbench.note.monospacedDigit()).lineLimit(1)
                            .foregroundStyle(evidence.needsAttention ? Workbench.warning : Workbench.verified)
                            .help(text)
                    } else if job.state.isTerminal || compact {
                        let total = job.totalBytes.map { " / " + WorkspaceFormat.bytes($0) } ?? ""
                        let count = job.state.isTerminal ? (job.totalBytes.map { " · " + WorkspaceFormat.bytes($0) } ?? "")
                            : (" · " + WorkspaceFormat.bytes(job.bytesDone) + total)
                        Text(TransferReadout.label(job) + count).font(Workbench.meta.monospacedDigit()).lineLimit(1)
                            .foregroundStyle(job.state == .failed ? Workbench.warning : Workbench.stone)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                if job.canCheckUpload { checkButton(job) }
                actions(for: job, inMenu: false)
            }
            if job.state == .running || job.state == .paused {
                if compact {
                    ByteTrack(fraction: TransferReadout.fraction(job), running: job.state == .running, color: TransferReadout.tint(job))
                        .id(job.id)
                } else {
                    TransferMeter(job: job)
                }
            }
            if let evidence {
                Text(evidence.detail).font(Workbench.meta.monospacedDigit()).foregroundStyle(Workbench.stone)
                    .textSelection(.enabled).lineLimit(1).help(evidence.detail)
            } else if job.state == .succeeded && job.canCheckUpload {
                Text("历史上传记录没有保存回执，可重新读取云端大小。").font(Workbench.meta).foregroundStyle(Workbench.stone)
            }
            if !note.isEmpty {
                HStack(spacing: 8) {
                    Text(note).font(Workbench.note).lineLimit(compact ? 1 : 2).help(note)
                        .textSelection(.enabled).foregroundStyle(job.state == .failed ? Workbench.warning : Workbench.stone)
                    Spacer(minLength: 2)
                    Button { local.showingMessage = true } label: {
                        Image(systemName: "info.circle").frame(width: 28, height: 24).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).help("查看完整说明").accessibilityLabel("查看完整说明")
                    .popover(isPresented: $local.showingMessage) {
                        ScrollView { Text(note).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                            .frame(width: 310, height: 115).padding(16)
                    }
                }
            }
        }
    }

    private func instruction(for job: CloudTransferItem) -> String {
        if workspace.cloudUploadChecks[job.id]?.result == .contentMismatch {
            return "内容与上传原件不同，已保留警告。请在访达中选择「验证云端副本」重新校验 SHA-256。"
        }
        if job.state == .running || job.state == .paused {
            if job.isFinder {
                return job.isUpload ? "由访达同步。提交前移出原文件可停止上传，拷出仍会同步。" : "取消仅停止本次访达下载请求。"
            }
            if !job.message.isEmpty && job.state == .running { return job.message }
            return job.isUpload ? "暂停后继续时会先核对云端，未提交的文件将重新发送。" :
                "继续时先核对版本与可用断点。版本变化或无法续传时从头下载。"
        }
        if !job.message.isEmpty { return job.message }
        if job.state == .failed && !job.canRetry { return "请从发起传输的位置重试。" }
        return ""
    }

    private func checkButton(_ job: CloudTransferItem) -> some View {
        let checking = workspace.checkingUploadIDs.contains(job.id)
        return Button { workspace.checkCloudUpload(job.id) } label: {
            Label(checking ? "核对中…" : "重新核对云端", systemImage: "arrow.clockwise")
                .lineLimit(1).fixedSize()
        }
        .controlSize(.small).disabled(checking)
        .help("只读取云端文件的大小和版本。核对完整内容请用访达的「验证云端副本」。")
    }

    private func focusRequestedTransfer() {
        guard let requested = workspace.requestedTransferID, workspace.jobs.contains(where: { $0.id == requested }) else { return }
        workspace.requestedTransferID = nil
        local.filter = .all
        local.selectedID = requested
        local.revealSelection = requested
    }

    @ViewBuilder private func actions(for job: CloudTransferItem, inMenu: Bool) -> some View {
        if inMenu, job.state == .queued, job.isUpload, !job.isFinder {
            Button("优先上传") { workspace.prioritize(job.id) }
        }
        if job.state == .queued, let date = job.notBefore, date > Date() {
            Button("立即开始") { workspace.runNow(job.id) }.controlSize(.small).disabled(readOnly)
        }
        if job.canPause {
            Button { workspace.pause(job.id) } label: { Label("暂停", systemImage: "pause.fill") }
                .controlSize(.small)
        }
        if job.canResume {
            Button { workspace.resume(job.id) } label: { Label("继续", systemImage: "play.fill") }
                .controlSize(.small).disabled(readOnly && job.isUpload)
        }
        if job.canCancel {
            Button(job.isUpload ? "取消上传" : (job.isFinder ? "取消本次下载" : "取消下载")) { workspace.cancel(job.id) }
                .controlSize(.small).mochiSecondaryControl()
        }
        if job.canRetry {
            if !job.isUpload {
                Button("重试下载") { workspace.retry(job.id) }.controlSize(.small)
            } else if inMenu {
                retryCommands(job).disabled(readOnly)
            } else {
                Menu { retryCommands(job) } label: { Text("重试") } primaryAction: { workspace.retry(job.id) }
                    .menuStyle(MochiMenuStyle()).controlSize(.small).disabled(readOnly)
            }
        }
        if job.canRemoveRecord {
            if inMenu {
                if job.canRetry { Divider() }
                removeButton(job)
            } else {
                Menu { removeButton(job) } label: {
                    Image(systemName: "ellipsis").frame(width: 28, height: 28).contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("更多传输操作").help("更多传输操作")
            }
        }
    }

    private func removeButton(_ job: CloudTransferItem) -> some View {
        Button(role: .destructive) { local.removal = job } label: {
            Label("删除记录…", systemImage: "trash")
        }.help("移除这条记录，保留本地和云端文件")
    }

    @ViewBuilder private func retryCommands(_ job: CloudTransferItem) -> some View {
        Button("按原名重试") { workspace.retry(job.id) }
        Button("更名后重试…") {
            local.newName = job.name
            local.renaming = job
        }
    }

}
