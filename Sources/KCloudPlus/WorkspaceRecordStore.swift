import Darwin
import Foundation

/// Five independent sidecar files, owned by the workspace on the main actor.
/// A failed read must never authorize saving an empty replacement.
final class WorkspaceRecordStore {
    enum SaveMode {
        case update, retry, clearIssues
    }

    private enum Revision: Equatable {
        case absent
        case regular(dev_t, ino_t, off_t, Int, Int)

        static func read(_ file: URL) throws -> Revision {
            var info = stat()
            guard lstat(file.path, &info) == 0 else {
                if errno == ENOENT { return .absent }
                throw CocoaError(.fileReadUnknown)
            }
            guard (info.st_mode & S_IFMT) == S_IFREG else { throw CocoaError(.fileReadUnknown) }
            return .regular(info.st_dev, info.st_ino, info.st_size,
                            info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec)
        }
    }

    private var revisions: [URL: Revision] = [:]
    private var protected = Set<URL>()
    private(set) var unsaved = Set<URL>()
    private var clearFailed = false

    private func names(_ files: Set<URL>) -> String {
        files.map { file in
            switch file.lastPathComponent {
            case "archived-sync-issues.json": tr("已清除记录")
            case "hidden-finder-transfers.json": tr("访达隐藏记录")
            case "recent-cloud-uploads.json": tr("最近上传")
            case "upload-batches.json": tr("上传批次")
            case "upload-evidence.json": tr("上传核验")
            default: tr("本地记录")
            }
        }.sorted().joined(separator: tr("、"))
    }

    var problem: String {
        var messages: [String] = []
        if !protected.isEmpty {
            messages.append(tr("\(names(protected))无法读取或已变化，已停止覆盖。请检查文件及权限后重启。"))
        }
        if !unsaved.isEmpty {
            messages.append(tr("\(names(unsaved))尚未保存。请检查磁盘空间与权限后重试。"))
        }
        if clearFailed { messages.append(tr("清除记录未保存，问题仍保留。请重新选择后清除。")) }
        return messages.joined()
    }

    func load<Value: Decodable>(_ file: URL, legacy: ((Data) throws -> Value)? = nil) -> Value? {
        do {
            let initial = try Revision.read(file)
            if initial == .absent {
                revisions[file] = initial
                return nil
            }
            let data = try Data(contentsOf: file)
            let value: Value
            do { value = try JSONDecoder().decode(Value.self, from: data) }
            catch {
                guard let legacy else { throw error }
                value = try legacy(data)
            }
            guard try Revision.read(file) == initial else { throw CocoaError(.fileReadUnknown) }
            revisions[file] = initial
            return value
        } catch {
            protected.insert(file)
            return nil
        }
    }

    /// Coalesce transient failures. Only a manual retry writes the latest
    /// in-memory value; no stale copies or deferred clear commands are queued.
    @discardableResult
    func save<Value: Encodable>(_ value: Value, to file: URL, mode: SaveMode = .update) -> Bool {
        guard !protected.contains(file), let expected = revisions[file] else { return false }
        if mode == .update && unsaved.contains(file) { return false }
        do {
            let parent = file.deletingLastPathComponent()
            let fm = FileManager.default
            try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            // Write privately before the rename. No fallible work after
            // publishing a clear that could tell the user it failed.
            let data = try JSONEncoder().encode(value)
            let staging = parent.appendingPathComponent(".mochi-record-" + UUID().uuidString)
            let fd = open(staging.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
            defer { try? fm.removeItem(at: staging) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.close()
            let next = try Revision.read(staging)
            guard try Revision.read(file) == expected else {
                protected.insert(file)
                unsaved.remove(file)
                return false
            }
            let flags = expected == .absent ? UInt32(RENAME_EXCL) : 0
            guard renamex_np(staging.path, file.path, flags) == 0 else { throw CocoaError(.fileWriteUnknown) }
            revisions[file] = next
            unsaved.remove(file)
            if mode == .clearIssues { clearFailed = false }
            return true
        } catch {
            if mode == .clearIssues { clearFailed = true }
            else { unsaved.insert(file) }
            return false
        }
    }
}
