import Foundation

/// Never replay a stale job automatically. An intact row recovered from a damaged
/// array can be resumed after the user checks its target. Keep the original bytes.
enum TransferLedger {
    struct Read {
        var items: [CloudTransferItem]
        var notice = ""
        var blocked = false
    }
    private static func checkpoint(_ file: URL) -> URL { file.appendingPathExtension("previous") }
    static func load(_ file: URL) -> Read {
        let fm = FileManager.default
        guard fm.fileExists(atPath: file.path) else {
            if fm.fileExists(atPath: checkpoint(file).path) {
                return fallback(file, reason: "队列文件缺失。")
            }
            return Read(items: [])
        }
        do {
            let data = try Data(contentsOf: file)
            if let items = try? JSONDecoder().decode([CloudTransferItem].self, from: data),
               Set(items.map(\.id)).count == items.count { return Read(items: items) }
            let copy = file.appendingPathExtension("damaged-" + UUID().uuidString)
            try data.write(to: copy, options: [.withoutOverwriting])
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
            guard let rows = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
                return fallback(file, reason: "队列损坏，已隔离原始记录。")
            }
            var ids = Set<UUID>()
            let good = rows.compactMap { row -> CloudTransferItem? in
                guard let object = row as? [String: Any],
                      let bytes = try? JSONSerialization.data(withJSONObject: object),
                      let job = try? JSONDecoder().decode(CloudTransferItem.self, from: bytes),
                      ids.insert(job.id).inserted else { return nil }
                return job
            }
            if good.isEmpty { return fallback(file, reason: "无法读取队列，已保留损坏记录。") }
            return paused(good, reason: "已隔离损坏记录，找回 \(good.count) 项，跳过 \(rows.count - good.count) 项。")
        } catch {
            return Read(items: [], notice: "无法读取或隔离原队列，已阻止覆盖。请检查磁盘与文件权限后重启。", blocked: true)
        }
    }
    private static func fallback(_ file: URL, reason: String) -> Read {
        guard let data = try? Data(contentsOf: checkpoint(file)),
              let jobs = try? JSONDecoder().decode([CloudTransferItem].self, from: data),
              Set(jobs.map(\.id)).count == jobs.count else { return Read(items: [], notice: reason + "没有可恢复的快照。请检查本机原件。") }
        return paused(jobs, reason: reason + "已读取上次快照。")
    }
    private static func paused(_ items: [CloudTransferItem], reason: String) -> Read {
        let rows = items.map { job in
            var item = job
            if item.state == .queued || item.state == .running {
                item.state = .paused
                item.message = "从队列中恢复，请确认目标后继续。"
            }
            return item
        }
        return Read(items: rows, notice: reason + "请核对恢复的任务后再继续。")
    }
    static func write(_ items: [CloudTransferItem], to file: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(items)
        if fm.fileExists(atPath: file.path) {
            let last = try Data(contentsOf: file)
            if last == data { return }
            if (try? JSONDecoder().decode([CloudTransferItem].self, from: last)) != nil {
                try last.write(to: checkpoint(file), options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: checkpoint(file).path)
            }
        }
        try data.write(to: file, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
