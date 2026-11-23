import FileProvider
import Foundation

/// File Provider may re-create an enumerator between pages. Continuations therefore reference an
/// immutable local result, including its final change anchor. A page never performs another PROPFIND.
struct ProviderPages {
    enum Kind: String { case items, changes }
    struct Row: Codable {
        let id: String
        let parent: String?
        let entry: DAVEntry?
        let local: ProviderLocalMetadata?
        let pinned: Bool?
        let readOnly: Bool?

        init(_ item: ProviderItem) {
            id = item.itemIdentifier.rawValue
            parent = item.parentItemIdentifier.rawValue
            entry = item.entry
            local = item.local
            pinned = item.pinned
            readOnly = item.readOnly
        }
        init(deleted: String) {
            id = deleted
            parent = nil
            entry = nil
            local = nil
            pinned = nil
            readOnly = nil
        }
        func item(in domain: NSFileProviderDomain) throws -> ProviderItem? {
            guard let parent, let entry, let local, let pinned, let readOnly else { return nil }
            return try ProviderItem(id: .init(id), parent: .init(parent), entry: entry, domain: domain,
                                    readOnly: readOnly, cachedLocal: local, cachedPinned: pinned)
        }
    }
    struct Page: Codable {
        let rows: [Row]
        let next: Data?
        let anchor: Data
    }
    private struct Cursor: Codable {
        let kind: String
        let group: UUID
        let number: Int
    }
    private let directory: URL
    init(account: String, container: NSFileProviderItemIdentifier, base: URL? = nil) {
        let root = base ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        directory = root.appendingPathComponent("KCloudProvider/Pages/" + ProviderStorage.key(account) + "/" + ProviderStorage.key(container.rawValue), isDirectory: true)
    }
    static func isContinuation(_ data: Data) -> Bool {
        data.first == 0x7b && data.count <= 500
    }
    func start(rows: [Row], kind: Kind, limit: Int, anchor: Data) throws -> Page {
        let size = max(1, min(limit, 512))
        guard rows.count > size else { return Page(rows: rows, next: nil, anchor: anchor) }
        let group = UUID()
        let dest = directory.appendingPathComponent(group.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            let encoder = JSONEncoder()
            func slice(_ begin: Int) throws -> Page {
                let end = min(begin + size, rows.count)
                let next = end < rows.count ? try encoder.encode(Cursor(kind: kind.rawValue, group: group, number: end / size)) : nil
                return Page(rows: Array(rows[begin..<end]), next: next, anchor: anchor)
            }
            for start in stride(from: size, to: rows.count, by: size) {
                try Task.checkCancellation()
                try encoder.encode(slice(start)).write(to: dest.appendingPathComponent(String(start / size)), options: .atomic)
            }
            try prune(except: dest)
            return try slice(0)
        } catch {
            try? FileManager.default.removeItem(at: dest)
            throw error
        }
    }
    func resume(_ data: Data, kind: Kind) throws -> Page {
        guard Self.isContinuation(data), let cursor = try? JSONDecoder().decode(Cursor.self, from: data),
              cursor.kind == kind.rawValue, cursor.number > 0 else { throw NSFileProviderError(.pageExpired) }
        let dir = directory.appendingPathComponent(cursor.group.uuidString, isDirectory: true)
        let file = dir.appendingPathComponent(String(cursor.number))
        guard let bytes = try? Data(contentsOf: file), let page = try? JSONDecoder().decode(Page.self, from: bytes) else {
            throw NSFileProviderError(.pageExpired)
        }
        // Recently resumed enumerations must survive alongside newly opened views of the same folder.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: dir.path)
        if page.next == nil { try? Data().write(to: dir.appendingPathComponent("completed"), options: .atomic) }
        return page
    }
    private func prune(except current: URL) throws {
        let now = Date()
        let dirs = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
        for dir in dirs where dir != current && UUID(uuidString: dir.lastPathComponent) != nil {
            let completed = FileManager.default.fileExists(atPath: dir.appendingPathComponent("completed").path)
            let expiry: TimeInterval = completed ? 300 : 86_400
            if let last = try? dir.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               now.timeIntervalSince(last) > expiry { try? FileManager.default.removeItem(at: dir) }
        }
    }
}
