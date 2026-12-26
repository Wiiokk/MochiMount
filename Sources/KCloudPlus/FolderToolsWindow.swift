import AppKit
import SwiftUI

@MainActor
final class FolderToolsWindow: NSObject, NSWindowDelegate {
    private let model: FolderTools
    private let window: NSWindow
    init(_ model: FolderTools) {
        self.model = model
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 590, height: 450),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()
        window.title = tr("云端文件夹")
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 440, height: 340)
        let content = NSHostingView(rootView: FolderToolsView(model: model))
        content.sizingOptions = []
        window.contentView = content
        window.setContentSize(.init(width: 590, height: 450))
        window.delegate = self
        window.center()
    }
    func present() { window.makeKeyAndOrderFront(nil); NSApp.activate() }
    func windowWillClose(_ notification: Notification) { model.cancelScan() }
}

private struct FolderToolsView: View {
    @ObservedObject var model: FolderTools
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker(tr("云端文件夹"), selection: $model.mode) {
                Text(tr("文件夹动态")).tag(0)
                Text(tr("大小盘点")).tag(1)
            }.labelsHidden().mochiAdaptivePicker()
            if model.mode == 0 {
                HStack {
                    Text(tr("关注的文件夹")).font(.headline)
                    Spacer()
                    Button(tr("添加子目录…")) { model.chooseWatchFolder() }.disabled(model.polling)
                    Button(model.polling ? tr("检查中…") : tr("立即检查")) { Task { await model.refresh() } }
                        .disabled(model.polling || model.watches.isEmpty)
                }
                Text(tr("每 5 分钟检查一层目录。可分别关注子目录，按变化类型接收汇总提醒。低流量或低电量模式下暂停自动检查。"))
                    .font(.callout).foregroundStyle(.secondary)
                List {
                    ForEach(model.watches) { watch in
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(watch.url.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle).help(watch.url.path)
                                if let error = watch.error { Text(error).font(Workbench.note).foregroundStyle(Workbench.warning) }
                                Text(watch.checked.map { tr("上次成功 ") + $0.formatted() } ?? tr("尚无成功记录"))
                                    .font(Workbench.note).foregroundStyle(Workbench.stone)
                            }
                            Spacer()
                            Menu {
                                ForEach(CloudFolderWatch.kinds, id: \.self) { kind in
                                    Toggle(kind, isOn: Binding(get: { watch.notificationKinds?.contains(kind) == true },
                                        set: { model.configureAlert(kind, enabled: $0, id: watch.id) }))
                                }
                            } label: {
                                Label(tr("通知"), systemImage: watch.notificationKinds?.isEmpty == false ? "bell.fill" : "bell.slash")
                            }.fixedSize()
                            Button(tr("取消关注")) { model.removeWatch(watch.id) }
                        }
                    }
                    if !model.changes.isEmpty {
                        Section(tr("最近变化")) {
                            ForEach(model.changes) { change in
                                HStack {
                                    Text(change.kind).foregroundStyle(.secondary)
                                    Text(change.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Text(change.date.formatted(date: .abbreviated, time: .shortened)).font(Workbench.meta)
                                    Button(tr("定位")) { model.reveal(change.kind == tr("移出") ? change.url.deletingLastPathComponent() : change.url) }
                                }
                            }
                        }
                    }
                }.listStyle(.inset)
            } else {
                HStack {
                    Text(model.scanURL?.lastPathComponent ?? tr("选择一个云端文件夹")).font(.headline).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if model.scanning { ProgressView().controlSize(.small); Button(tr("停止统计")) { model.cancelScan() } }
                    else if let url = model.scanURL {
                        if model.scanFinished && model.scan.unreadable > 0 {
                            Button(tr("重试失败目录")) { model.count(url, retryOnly: true) }
                        }
                        Button(tr("重新统计")) { model.count(url) }.mochiSecondaryControl()
                    }
                }
                Text(model.scanURL == nil ? tr("在访达右键选「统计云端文件夹大小」。") :
                     tr("\(size(model.scan.bytes, partial: !model.scanFinished || model.scan.incomplete)) · \(model.scan.fileCount) 个文件 · \(model.scan.directoryCount) 个子文件夹"))
                    .foregroundStyle(.secondary).monospacedDigit()
                List {
                    Section(tr("各子文件夹（含下级）")) {
                        ForEach(model.scan.subfolders.sorted { ($0.value, $0.key.path) > ($1.value, $1.key.path) }, id: \.key) { row in
                            entry(row.key, bytes: row.value, partial: !model.scanFinished || model.scan.isIncomplete(row.key))
                        }
                    }
                    if !model.scan.denied.isEmpty {
                        Section(tr("暂不可读")) {
                            ForEach(model.scan.denied.keys.sorted(by: { $0.path < $1.path }), id: \.self) { url in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(url.path).lineLimit(2).truncationMode(.middle)
                                    Text(model.scan.denied[url]?.reason ?? "").font(Workbench.note).foregroundStyle(Workbench.warning)
                                }
                            }
                        }
                    }
                    Section(tr("最大的文件")) {
                        ForEach(model.scan.largest) { file in entry(file.url, bytes: file.size ?? 0) }
                    }
                }.listStyle(.inset)
                if model.scan.unknownSizes + model.scan.unreadable > 0 {
                    Text(tr("\(model.scan.unknownSizes) 项大小未知，\(model.scan.unreadable) 个目录暂不可读")).font(.caption)
                }
            }
            if !model.message.isEmpty { Text(model.message).font(Workbench.note).foregroundStyle(Workbench.stone) }
        }.padding(20).background(Workbench.background).buttonStyle(MochiButtonStyle(paper: true))
    }
    private func size(_ value: Int64, partial: Bool = false) -> String {
        if partial && value == 0 { return tr("大小未知") }
        let prefix = partial ? tr("至少 ") : ""
        return prefix + ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
    private func entry(_ url: URL, bytes: Int64, partial: Bool = false) -> some View {
        HStack {
            Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
            Spacer()
            Text(size(bytes, partial: partial)).monospacedDigit()
            Button(tr("定位")) { model.reveal(url) }
        }
    }
}
