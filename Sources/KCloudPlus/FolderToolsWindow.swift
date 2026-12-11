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
        window.title = "云端文件夹"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 440, height: 340)
        window.contentView = NSHostingView(rootView: FolderToolsView(model: model))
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
            Picker("云端文件夹", selection: $model.mode) {
                Text("文件夹动态").tag(0)
                Text("大小盘点").tag(1)
            }.pickerStyle(.segmented).labelsHidden()
            if model.mode == 0 {
                HStack {
                    Text("关注的文件夹").font(.headline)
                    Spacer()
                    Button(model.polling ? "检查中…" : "立即检查") { Task { await model.refresh() } }
                        .disabled(model.polling || model.watches.isEmpty)
                }
                Text("在访达右键选「关注此文件夹」。MochiMount 运行时每 5 分钟检查一层目录。")
                    .font(.callout).foregroundStyle(.secondary)
                List {
                    ForEach(model.watches) { watch in
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(watch.url.lastPathComponent).font(.headline)
                                Text(watch.error ?? watch.checked.map { "上次检查 " + $0.formatted() } ?? "正在建立初始记录")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("取消关注") { model.removeWatch(watch.id) }
                        }
                    }
                    if !model.changes.isEmpty {
                        Section("最近变化") {
                            ForEach(model.changes) { change in
                                HStack {
                                    Text(change.kind).foregroundStyle(.secondary)
                                    Text(change.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Text(change.date, style: .time).font(.caption)
                                    Button("定位") { model.reveal(change.kind == "移出" ? change.url.deletingLastPathComponent() : change.url) }
                                }
                            }
                        }
                    }
                }.listStyle(.inset)
            } else {
                HStack {
                    Text(model.scanURL?.lastPathComponent ?? "选择一个云端文件夹").font(.headline)
                    Spacer()
                    if model.scanning { ProgressView().controlSize(.small); Button("停止统计") { model.cancelScan() } }
                    else if let url = model.scanURL { Button("重新统计") { model.count(url) } }
                }
                Text(model.scanURL == nil ? "在访达右键选「统计云端文件夹大小」。" :
                     "\(size(model.scan.bytes)) · \(model.scan.fileCount) 个文件 · \(model.scan.directoryCount) 个子文件夹")
                    .foregroundStyle(.secondary).monospacedDigit()
                List {
                    Section("各子文件夹（含下级）") {
                        ForEach(model.scan.subfolders.sorted { ($0.value, $0.key.path) > ($1.value, $1.key.path) }, id: \.key) { row in
                            entry(row.key, bytes: row.value)
                        }
                    }
                    Section("最大的文件") {
                        ForEach(model.scan.largest) { file in entry(file.url, bytes: file.size ?? 0) }
                    }
                }.listStyle(.inset)
                if model.scan.unknownSizes + model.scan.unreadable > 0 {
                    Text("\(model.scan.unknownSizes) 项大小未知，\(model.scan.unreadable) 个目录暂不可读").font(.caption)
                }
            }
            if !model.message.isEmpty { Text(model.message).font(.caption).foregroundStyle(.secondary) }
        }.padding(20).background(Workbench.background)
    }
    private func size(_ value: Int64) -> String {
        let prefix = value == .max && model.scan.exceedsRange ? "≥ " : ""
        return prefix + ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
    private func entry(_ url: URL, bytes: Int64) -> some View {
        HStack {
            Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
            Spacer()
            Text(size(bytes)).monospacedDigit()
            Button("定位") { model.reveal(url) }
        }
    }
}
