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

private enum TransferReadout {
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
        guard let total = job.totalBytes, total > 0 else { return nil }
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
            if fraction(job) == 1 { return job.isUpload ? "等待服务端确认" : "正在完成下载" }
            return job.isUpload ? "正在上传" : "正在下载"
        case .queued: return "等待中"
        case .paused: return "已暂停"
        case .succeeded: return job.reviewTitle ?? (job.isUpload && job.uploadConfirmation != nil ? "云端已确认" : "已完成")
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
            .font(.caption2.monospacedDigit()).foregroundStyle(InstrumentInk.label)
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

private struct TransferInstrument: View {
    let jobs: [CloudTransferItem]
    let uploads: [Double?]
    let downloads: [Double?]
    let showsChart: Bool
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
            if showsChart {
                seam
                ThroughputHistory(uploads: uploads, downloads: downloads)
                    .frame(maxWidth: .infinity).frame(height: 51).padding(.horizontal, 15)
            }
        }
        .padding(.vertical, 11)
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
        Rectangle().fill(.white.opacity(contrast == .increased ? 0.38 : 0.17)).frame(width: 1, height: 41)
            .accessibilityHidden(true)
    }

    private func channel(upload: Bool) -> some View {
        let active = jobs.filter { $0.state == .running && $0.isUpload == upload }
        let samples = active.compactMap(\.speedBytesPerSecond)
        let complete = !active.isEmpty && samples.count == active.count && samples.allSatisfy { $0.isFinite && $0 >= 0 }
        let speed = complete ? TransferReadout.rate(samples.reduce(0, +)) : nil
        let parts = speed?.split(separator: " ", maxSplits: 1)
        let ink = upload ? InstrumentInk.upload : InstrumentInk.download
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: upload ? "arrow.up.right" : "arrow.down.left").font(.caption.bold())
                Text(upload ? "上传速率" : "下载速率").font(.caption.weight(.semibold))
                Spacer(minLength: 3)
                Text(active.isEmpty ? "空闲" : "\(active.count) 项")
                    .font(.caption2.monospacedDigit()).foregroundStyle(InstrumentInk.label)
            }
            .foregroundStyle(ink)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(verbatim: parts?.first.map(String.init) ?? "—")
                    .font(.system(size: 27, weight: .medium, design: .monospaced))
                if let parts, parts.count == 2 {
                    Text(verbatim: String(parts[1])).font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(ink)
                }
            }.lineLimit(1).minimumScaleFactor(0.72)
        }
        .padding(.horizontal, 15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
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
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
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
}

@MainActor struct TransfersPane: View {
    @ObservedObject var workspace: WorkspaceModel
    let readOnly: Bool
    let showFiles: () -> Void
    @StateObject private var local = QueueViewState()

    private var visible: [CloudTransferItem] { workspace.jobs.filter(local.filter.includes) }
    private var selected: CloudTransferItem? { visible.first { $0.id == local.selectedID } }
    private var completedCount: Int { workspace.jobs.filter { $0.state == .succeeded || $0.state == .cancelled }.count }

    var body: some View {
        GeometryReader { size in
            VStack(alignment: .leading, spacing: 0) {
                TransferInstrument(jobs: workspace.jobs, uploads: workspace.uploadRateHistory,
                                   downloads: workspace.downloadRateHistory, showsChart: size.size.width >= 650)
                    .padding(.horizontal, 12).padding(.top, 10)
                VStack(alignment: .leading, spacing: 0) {
                    if let batch = workspace.uploadBatches.first {
                        HStack(spacing: 10) {
                            Image(systemName: batch.needsAttentionCount > 0 ? "exclamationmark.icloud" : "square.stack.3d.up")
                                .foregroundStyle(batch.needsAttentionCount > 0 ? Color.orange : Color.secondary)
                            Text(batch.summary).font(.callout).monospacedDigit().lineLimit(1)
                            Spacer(minLength: 5)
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
                        List(visible, selection: $local.selectedID) { job in
                            row(job, spacious: size.size.width > 675)
                                .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                                .tag(job.id)
                        }.listStyle(.inset)
                        .scrollContentBackground(.hidden)
                        .contextMenu(forSelectionType: UUID.self) { ids in
                            if let id = ids.first, let job = visible.first(where: { $0.id == id }) {
                                actions(for: job, inMenu: true)
                            }
                        }
                        .onDeleteCommand {
                            if let selected, selected.canRemoveRecord { local.removal = selected }
                        }
                        if let selected {
                            Divider().mochiTrayEdge()
                            details(selected).id(selected.id).transition(.opacity)
                                .padding(.horizontal, 18).padding(.vertical, 12)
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
                    }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .padding(.horizontal, 18).padding(.vertical, 7)
                }
                .mochiCollectionTray()
            }
        }
        .mochiFeedback(local.selectedID)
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

    private func row(_ job: CloudTransferItem, spacious: Bool) -> some View {
        let fraction = TransferReadout.fraction(job)
        return HStack(spacing: 10) {
            DirectionLabel(upload: job.isUpload).frame(width: 46, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                Text(job.name).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle).help(job.name)
                Text(job.isFinder ? "访达" : "MochiMount").font(.caption).foregroundStyle(.secondary)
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
                            Text(verbatim: rate).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    ByteTrack(fraction: fraction, running: job.state == .running,
                              color: TransferReadout.tint(job).opacity(job.state == .paused ? 0.62 : 1))
                }.frame(width: spacious ? 147 : 70)
            } else {
                let confirmed = job.isUpload && job.uploadConfirmation != nil
                let symbol = confirmed ? "checkmark.icloud" : statusSymbol(job.state)
                let tint: Color = job.state == .failed ? .red : (confirmed ? Workbench.verified : .secondary)
                Label(TransferReadout.label(job), systemImage: job.needsFileReview ? "exclamationmark.icloud" : symbol)
                    .font(.caption).foregroundStyle(job.needsFileReview ? Color.orange : tint)
            }
        }
        .padding(.vertical, 4).contentShape(Rectangle())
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

    private func details(_ job: CloudTransferItem) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 9) {
                FileGlyph(name: job.name, directory: false, side: 20)
                Text(job.name).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                actions(for: job, inMenu: false)
            }
            TransferMeter(job: job)
            if job.isUpload { uploadEvidence(job) }
            if !job.message.isEmpty { Text(job.message).font(.callout).textSelection(.enabled).foregroundStyle(job.state == .failed ? Color.red : .secondary) }
            if job.isFinder && job.state == .running && !job.canPause && !job.canCancel {
                Label(job.isUpload ? "这项上传由访达同步。尚未提交时，可将原文件移出云盘位置以停止上传。" : "这项下载由访达管理。", systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
            }
            if job.state == .failed && !job.canRetry {
                Text("请从发起传输的位置重试。").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func uploadEvidence(_ job: CloudTransferItem) -> some View {
        if job.state == .succeeded {
            let check = workspace.cloudUploadChecks[job.id]
            let checking = workspace.checkingUploadIDs.contains(job.id)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    uploadConfirmationSummary(job, check: check).fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 2)
                    uploadCheckButton(job, checking: checking)
                }
                VStack(alignment: .leading, spacing: 7) {
                    uploadConfirmationSummary(job, check: check)
                    uploadCheckButton(job, checking: checking)
                }
            }
        } else if job.state == .running, let total = job.totalBytes, job.bytesDone >= total {
            Label("服务端确认中", systemImage: "icloud.and.arrow.up")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func uploadConfirmationSummary(_ job: CloudTransferItem, check: UploadCloudCheck?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let original = job.uploadConfirmation {
                let subject = job.hasConflictCopy ? "冲突副本已确认" : "云端已确认"
                Label(subject + " · " + WorkspaceFormat.bytes(original.bytes), systemImage: "checkmark.icloud")
                    .font(.callout.weight(.semibold)).foregroundStyle(Workbench.verified)
                    .help("\(original.name) · \(original.bytes.formatted()) 字节")
                Text(original.confirmedAt.formatted(date: .abbreviated, time: .shortened) + " · " + original.name)
                    .lineLimit(2).truncationMode(.middle)
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Label("历史完成记录", systemImage: "clock").font(.callout.weight(.medium))
                Text("本次记录未保存云端核对时间。").font(.caption).foregroundStyle(.secondary)
            }
            if let check {
                Text(checkLabel(check) + " · " + check.checkedAt.formatted(date: .omitted, time: .shortened))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(check.result == .matched || check.result == .sizeOnly ? Workbench.verified : .orange)
                    .textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private func uploadCheckButton(_ job: CloudTransferItem, checking: Bool) -> some View {
        if job.canCheckUpload {
            HStack(spacing: 6) {
                if checking { ProgressView().controlSize(.small).accessibilityLabel("正在核对云端") }
                Button { workspace.checkCloudUpload(job.id) } label: { Label("重新核对云端", systemImage: "arrow.clockwise") }
                    .mochiSecondaryControl().controlSize(.small).disabled(checking)
                    .help("读取 123 云盘上最终文件的大小和可用版本信息")
            }
        }
    }

    private func checkLabel(_ check: UploadCloudCheck) -> String {
        switch check.result {
        case .matched: return "复核通过，当前大小与版本信息一致"
        case .sizeOnly: return "云端文件存在，大小一致"
        case .changed: return "云端文件与上传记录有差异"
        case .missing: return "当前云端未找到此文件"
        case .unavailable: return "暂未能完成云端复核"
        }
    }

    private func focusRequestedTransfer() {
        guard let requested = workspace.requestedTransferID, workspace.jobs.contains(where: { $0.id == requested }) else { return }
        workspace.requestedTransferID = nil
        local.filter = .all
        local.selectedID = requested
    }

    @ViewBuilder private func actions(for job: CloudTransferItem, inMenu: Bool) -> some View {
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
                .controlSize(.small)
        }
        if job.canRetry {
            if !job.isUpload {
                Button("重新下载") { workspace.retry(job.id) }.controlSize(.small)
            } else if inMenu {
                retryCommands(job).disabled(readOnly)
            } else {
                Menu { retryCommands(job) } label: { Text("重试") } primaryAction: { workspace.retry(job.id) }
                    .menuStyle(MochiMenuStyle()).controlSize(.small).disabled(readOnly)
            }
        }
        if job.canRemoveRecord {
            if inMenu && job.canRetry { Divider() }
            Button(role: .destructive) { local.removal = job } label: {
                Label("删除记录…", systemImage: "trash")
            }
            .controlSize(.small)
            .help("从传输队列移除这条记录，保留本地和云端文件")
        }
    }

    @ViewBuilder private func retryCommands(_ job: CloudTransferItem) -> some View {
        Button("按原名重试") { workspace.retry(job.id) }
        Button("更名后重试…") {
            local.newName = job.name
            local.renaming = job
        }
    }

}
