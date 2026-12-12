import AppKit
import SwiftUI
import IOKit.pwr_mgt

enum UploadSourceMode: String, CaseIterable {
    case current = "锁定当前版本", latest = "上传届时版本"
}

enum QueuePlanning {
    static func ready(bytes: Int64?, used: Int64, cap: Int, night: Bool, now: Date, calendar: Calendar = .current) -> String? {
        let hour = calendar.component(.hour, from: now)
        if night, (bytes ?? .max) >= 1_000_000_000, (7..<23).contains(hour) { return "大文件等待 23:00" }
        if cap > 0, used >= Int64(cap) * 1_000_000_000 { return "已达到今日流量提醒值" }
        return nil
    }
    static func estimate(_ bytes: Int64, speed: Double?) -> String? {
        guard bytes > 0, let speed, speed.isFinite, speed > 0 else { return nil }
        let seconds = Double(bytes) / speed
        guard seconds < 365 * 86400 else { return nil }
        if seconds < 60 { return "\(max(1, Int(ceil(seconds)))) 秒" }
        if seconds < 3600 { return "\(Int(ceil(seconds / 60))) 分钟" }
        return "\(Int(seconds / 3600)) 小时 \(Int(seconds / 60) % 60) 分"
    }
}

enum QueueSnapshot {
    static func target(_ id: UUID) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("KCloud+/QueueSnapshots").appendingPathComponent(id.uuidString)
    }
    static func freeze(_ file: URL, id: UUID) async throws -> (URL, Int64) {
        let access = file.startAccessingSecurityScopedResource()
        defer { if access { file.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let target = target(id)
        let props: Set<URLResourceKey> = [.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey,.contentModificationDateKey]
        let original = try file.resourceValues(forKeys: props)
        guard original.isRegularFile == true, original.isSymbolicLink != true else { throw FileCacheError.unsafe }
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.copyItem(at: file, to: target)
        do {
            guard try target.resourceValues(forKeys: props).isSymbolicLink != true else { throw FileCacheError.unsafe }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            let proof = try await ManagedUpload.fingerprint(target)
            guard try await ManagedUpload.fingerprint(file) == proof else { throw FileCacheError.remoteChanged }
            return (target, Int64(original.fileSize ?? 0))
        } catch { release(id); throw error }
    }
    static func release(_ id: UUID) { try? FileManager.default.removeItem(at: target(id)) }
}

/// A single user-selected action per batch. macOS may decline a sleep request.
@MainActor enum AfterTransfer {
    static func sleep() {
        let port = IOPMFindPowerManagement(mach_port_t(MACH_PORT_NULL))
        let ok = port != 0 && IOPMSleepSystem(port) == kIOReturnSuccess
        if port != 0 { IOServiceClose(port) }
        if !ok {
            let alert = NSAlert()
            alert.messageText = "macOS 没有接受睡眠请求"
            alert.informativeText = "传输已经完成。你可以从苹果菜单选择“睡眠”。"
            alert.runModal()
        }
    }
}

struct QueuePolicyControls: View {
    @AppStorage("mm.queue.small") private var small = false
    @AppStorage("mm.queue.night") private var night = false
    @AppStorage("mm.queue.cap") private var cap = 0
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("优先发送小文件", isOn: $small)
            Toggle("1 GB 及以上的文件只在 23:00 至 07:00 开始上传", isOn: $night)
            HStack {
                Text("每日流量提醒与排队阈值")
                Spacer()
                Picker("每日流量", selection: $cap) {
                    ForEach([0,1,2,5,10,20,50,100], id: \.self) { n in Text(n == 0 ? "不限制" : "\(n) GB").tag(n) }
                }.labelsHidden().frame(width: 116)
            }
            Text("仅影响应用上传队列。按已记录的文件流量估算，达到阈值后推迟后续任务。不会打断当前文件或访达同步。")
                .font(Workbench.note).foregroundStyle(Workbench.stone).fixedSize(horizontal: false, vertical: true)
        }.toggleStyle(.switch).font(Workbench.label).padding(.vertical, 14)
    }
}

struct QueueMessage: View {
    @ObservedObject var workspace: WorkspaceModel
    var body: some View {
        let critical = !workspace.persistenceProblem.isEmpty
        let message = critical ? workspace.persistenceProblem : workspace.recoveryNotice
        if !message.isEmpty {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: critical ? "exclamationmark.triangle.fill" : "info.circle")
                Text(message).font(Workbench.note).fixedSize(horizontal: false, vertical: true)
                Spacer()
                if critical { Button("重试保存") { workspace.attemptSave() }.mochiSecondaryControl() }
                else { Button("知道了") { workspace.acknowledgeQueueRepair() }.mochiSecondaryControl() }
            }.foregroundStyle(Workbench.warning).padding(12).background(Workbench.warning.opacity(0.08))
        }
    }
}


struct QueueDrag: ViewModifier {
    @ObservedObject var workspace: WorkspaceModel
    let job: CloudTransferItem
    @ViewBuilder func body(content: Content) -> some View {
        if job.state == .queued, !job.isFinder, job.isUpload {
            content.draggable("mochimount-order/" + job.id.uuidString)
                .dropDestination(for: String.self) { items, _ in
                    guard let item = items.first, item.hasPrefix("mochimount-order/"),
                          let id = UUID(uuidString: String(item.dropFirst("mochimount-order/".count))) else { return false }
                    workspace.prioritize(id, before: job.id)
                    return true
                }.help("拖到另一项之前以调整应用上传顺序")
        } else { content }
    }
}
