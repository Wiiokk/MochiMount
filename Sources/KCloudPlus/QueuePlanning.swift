import AppKit
import SwiftUI

enum UploadSourceMode: String, CaseIterable {
    case current = "锁定当前版本", latest = "上传届时版本"
}

enum QueuePlanning {
    static func ready(bytes: Int64?, used: Int64, cap: Int, night: Bool, now: Date, calendar: Calendar = .current) -> String? {
        let hour = calendar.component(.hour, from: now)
        if night, (bytes ?? .max) >= 1_000_000_000, (7..<23).contains(hour) { return tr("大文件等待 23:00") }
        if cap > 0, used / 1_000_000_000 >= Int64(cap) { return tr("已达到今日流量提醒值") }
        return nil
    }
    static func estimate(_ bytes: Int64, speed: Double?) -> String? {
        guard bytes > 0, let speed, speed.isFinite, speed > 0 else { return nil }
        let seconds = Double(bytes) / speed
        guard seconds < 365 * 86400 else { return nil }
        if seconds < 60 { return tr("\(max(1, Int(ceil(seconds)))) 秒") }
        if seconds < 3600 { return tr("\(Int(ceil(seconds / 60))) 分钟") }
        return tr("\(Int(seconds / 3600)) 小时 \(Int(seconds / 60) % 60) 分")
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

struct QueueMessage: View {
    @ObservedObject var workspace: WorkspaceModel
    var showFinderWarning = true
    var body: some View {
        let critical = !workspace.persistenceProblem.isEmpty
        let message = critical ? workspace.persistenceProblem : workspace.recoveryNotice
        if message.isEmpty && showFinderWarning && workspace.finderStatusStale {
            HStack(spacing: 10) {
                Label(tr("暂时无法更新访达进度。保留上次记录，正在自动重试。"), systemImage: "clock.arrow.circlepath")
                    .font(Workbench.note).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(tr("刷新")) { workspace.refreshFinderActivity() }.mochiSecondaryControl()
            }.foregroundStyle(Workbench.warning).padding(12).background(Workbench.warning.opacity(0.08))
        } else if !message.isEmpty {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: critical ? "exclamationmark.triangle.fill" : "info.circle")
                Text(message).font(Workbench.note).fixedSize(horizontal: false, vertical: true)
                Spacer()
                if !critical {
                    Button(tr("知道了")) { workspace.acknowledgeQueueRepair() }.mochiSecondaryControl()
                } else if !workspace.ledgerLocked {
                    Button(tr("重试保存")) { workspace.attemptSave() }.mochiSecondaryControl()
                }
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
                }.help(tr("拖到另一项之前以调整应用上传顺序"))
        } else { content }
    }
}
