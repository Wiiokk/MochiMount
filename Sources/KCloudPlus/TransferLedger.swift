import CryptoKit
import Foundation

/// A recovered queue may predate a cancellation. Only a complete primary
/// ledger can resume jobs automatically. Preserve the bytes of damaged files.
enum TransferLedger {
    struct Read {
        var items: [CloudTransferItem]
        var notice = ""
        var blocked = false
    }

    private static func checkpoint(_ file: URL) -> URL { file.appendingPathExtension("previous") }
    private static func marker(_ file: URL) -> URL { file.appendingPathExtension("saving") }

    private static func readIfPresent(_ file: URL) throws -> Data? {
        // fileExists can also return false on a permissions error. A missing
        // queue is safe to create, an inaccessible one must never be replaced.
        let attributes: [FileAttributeKey: Any]
        do { attributes = try FileManager.default.attributesOfItem(atPath: file.path) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular else { throw CocoaError(.fileReadUnknown) }
        return try Data(contentsOf: file)
    }

    private static func valid(_ job: CloudTransferItem) -> Bool {
        job.validRetryCount && job.bytesDone >= 0 && (job.totalBytes ?? 0) >= 0 &&
            (job.direction == nil || job.direction == "upload" || job.direction == "download")
    }

    private static func validQueue(_ jobs: [CloudTransferItem]) -> Bool {
        var ids = Set<UUID>()
        return jobs.allSatisfy { valid($0) && ids.insert($0.id).inserted }
    }

    private static func decoded(_ data: Data) -> [CloudTransferItem]? {
        guard let jobs = try? JSONDecoder().decode([CloudTransferItem].self, from: data),
              validQueue(jobs) else { return nil }
        return jobs
    }

    private static func quarantine(_ data: Data, at file: URL) throws {
        // Repeated starts with a full disk or a failed repair must not create
        // another copy of the same damaged file every time.
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let copy = file.appendingPathExtension("damaged-" + digest)
        if let saved = try readIfPresent(copy) {
            guard saved == data else { throw CocoaError(.fileWriteFileExists) }
        } else {
            try data.write(to: copy, options: .withoutOverwriting)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
    }

    private static func salvage(_ data: Data) -> [CloudTransferItem] {
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return [] }
        // A malformed duplicate can still identify a conflicting destination.
        // Don't guess which of two rows sharing a task ID is authoritative.
        var seen = Set<UUID>(), conflicts = Set<UUID>()
        let jobs = rows.compactMap { row -> CloudTransferItem? in
            guard let object = row as? [String: Any], let key = object["id"] as? String,
                  let id = UUID(uuidString: key) else { return nil }
            guard seen.insert(id).inserted else { conflicts.insert(id); return nil }
            guard let bytes = try? JSONSerialization.data(withJSONObject: object),
                  let job = try? JSONDecoder().decode(CloudTransferItem.self, from: bytes),
                  valid(job) else { return nil }
            return job
        }
        return jobs.filter { !conflicts.contains($0.id) }
    }

    static func load(_ file: URL) -> Read {
        do {
            let interrupted = try readIfPresent(marker(file)) != nil
            let primary = try readIfPresent(file)
            if let primary {
                if let jobs = decoded(primary) {
                    return interrupted ? paused(jobs, reason: tr("上次队列保存中断，记录可能已过期。")) : Read(items: jobs)
                }
                try quarantine(primary, at: file)
                let jobs = salvage(primary)
                if !jobs.isEmpty { return paused(jobs, reason: tr("已隔离损坏记录，找回 \(jobs.count) 项。")) }
            }
            let reason = primary == nil ? tr("队列文件缺失。") : tr("已隔离损坏的队列。")
            let previous = checkpoint(file)
            if let backup = try readIfPresent(previous) {
                if let jobs = decoded(backup) { return paused(jobs, reason: reason + tr("已读取上次快照。")) }
                try quarantine(backup, at: previous)
                let jobs = salvage(backup)
                if !jobs.isEmpty { return paused(jobs, reason: reason + tr("已从受损快照找回 \(jobs.count) 项。")) }
            } else if primary == nil, !interrupted {
                return Read(items: [])
            }
            return Read(items: [], notice: reason + tr("没有可恢复的快照。请检查本机原件。"))
        } catch {
            return Read(items: [], notice: tr("无法读取或隔离队列及快照，已阻止覆盖。请检查磁盘与文件权限后重启。"), blocked: true)
        }
    }

    private static func paused(_ items: [CloudTransferItem], reason: String) -> Read {
        let rows = items.map { job in
            var item = job
            if item.state == .queued || item.state == .running {
                item.state = .paused
                item.message = tr("从队列中恢复，请确认目标后继续。")
            }
            return item
        }
        return Read(items: rows, notice: reason + tr("请核对恢复的任务后再继续。"))
    }

    static func write(_ items: [CloudTransferItem], to file: URL) throws {
        guard validQueue(items) else { throw CocoaError(.fileWriteUnknown) }
        let fm = FileManager.default
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(items)
        let last = try readIfPresent(file)
        // Losing a cancellation between snapshot rotation and primary replacement
        // would leave an intact but stale primary. Keep this flag on any error.
        let flag = marker(file)
        let pending = try readIfPresent(flag)
        if let pending, !pending.isEmpty { throw CocoaError(.fileWriteFileExists) }
        if last != data, pending == nil {
            try Data().write(to: flag, options: .withoutOverwriting)
        }
        let previous = checkpoint(file)
        let backup = try readIfPresent(previous)
        let intact = last == data || last.flatMap(decoded) != nil
        if let last, !intact { try quarantine(last, at: file) }
        let usableBackup = backup == data || (intact && backup == last) || backup.flatMap(decoded) != nil
        if let backup, !usableBackup { try quarantine(backup, at: previous) }

        // Seed on first use. A damaged primary must never rotate over the
        // only intact snapshot, even if the damaged array was decodable.
        if let last, intact, last != data {
            if backup != last { try save(last, to: previous) }
        } else if !usableBackup {
            try save(data, to: previous)
        }
        if last != data { try save(data, to: file) }
        if last != data || pending != nil { try fm.removeItem(at: flag) }
    }

    private static func save(_ data: Data, to file: URL) throws {
        try data.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
