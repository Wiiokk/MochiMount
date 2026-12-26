import Foundation
import Darwin
import CryptoKit

enum TidyKind: String, CaseIterable, Sendable {
    case all = "所有文件", duplicate = "同大小", near = "同名或近似", huge = "大文件", old = "一年未修改", temporary = "临时文件", empty = "空目录"
}

struct TidyNaming: Equatable {
    var prefix = ""
    var find = ""
    var replace = ""
    var suffix = ""
    var sequence = false
    var replaceStem = false
    var lower = false
    var date = false
    var group = false
    func output(_ e: DAVEntry, ordinal: Int) -> [String]? {
        let base = e.name as NSString
        var stem = replaceStem ? "" : base.deletingPathExtension
        if !find.isEmpty { stem = stem.replacingOccurrences(of:find,with:replace) }
        let ext = lower ? base.pathExtension.lowercased() : base.pathExtension
        var ymd = ""
        if let date = e.modifiedAt {
            let d = Calendar(identifier:.gregorian).dateComponents(in:.current,from:date)
            ymd = String(format:"%04d-%02d-%02d",d.year ?? 0,d.month ?? 0,d.day ?? 0)
        } else if group || date { return nil }
        let name = (date ? ymd + "_" : "") + prefix + stem + suffix
            + (sequence ? String(format:"_%03d",ordinal) : "") + (ext.isEmpty ? "" : "." + ext)
        guard !name.hasPrefix("."), !name.hasSuffix("."), name == name.trimmingCharacters(in:.whitespacesAndNewlines),
              name.utf8.count <= 240, !name.hasPrefix("MochiMount-Recovery-"),
              name.rangeOfCharacter(from: CharacterSet(charactersIn:"\\/:*?\"<>|").union(.controlCharacters)) == nil,
              DropDestinations.validComponent(name) else { return nil }
        return (group ? [String(ymd.prefix(7))] : []) + [name]
    }
}

struct TidyEntry: Identifiable, Sendable {
    var path: [String]
    let remote: DAVEntry
    var id: String { path.joined(separator:"/") }
    var match: Set<TidyKind> = [.all]
    var key: String {
        (remote.name as NSString).deletingPathExtension.lowercased().replacingOccurrences(
            of: #"([ _.-]*(副本|拷贝|copy|final|最终版|v[0-9.]+|\([0-9]+\)))+$"#,with:"",options:.regularExpression)
    }
    static func candidates(_ rows: [Self], now: Date = Date()) -> [Self] {
        let names = Dictionary(grouping: rows, by: \.key)
        let sizes = Dictionary(grouping: rows, by: { $0.remote.size })
        return rows.map { row in
            guard !row.remote.isDirectory else { return row }
            var item = row
            if (row.remote.size ?? 0) >= 500_000_000 { item.match.insert(.huge) }
            if let time = row.remote.modifiedAt, now.timeIntervalSince(time) > 365*86400 { item.match.insert(.old) }
            if (names[row.key]?.count ?? 0) > 1 { item.match.insert(.near) }
            if row.remote.size != nil, (sizes[row.remote.size]?.count ?? 0) > 1 { item.match.insert(.duplicate) }
            if row.remote.name.hasPrefix("~$") || ["tmp","temp","part","download","bak"].contains(row.remote.url.pathExtension.lowercased()) {
                item.match.insert(.temporary)
            }
            return item
        }
    }
    static func scan(_ start: [String], recursive: Bool, credentials c: DAVAccessCredentials) async throws -> ([Self],Int) {
        var todo = [start], rows = [Self]()
        var visited = Set<[String]>()
        var omitted = 0
        while let path = todo.popLast() {
            try Task.checkCancellation()
            if visited.count >= 250 || rows.count >= 10_000 { omitted += todo.count + 1; break }
            guard visited.insert(path).inserted else { continue }
            let target = try path.reduce(c.endpoint) { try DAVFiles.safeChildURL(endpoint:c.endpoint,directory:$0,name:$1) }
            let listing: [DAVEntry]
            do {
                listing = try await DAVFiles.list(endpoint:c.endpoint,username:c.username,password:c.password,
                                                  directory:target,timeout:30,requireComplete:true)
            } catch {
                if path == start || ReconnectReason.recognizes(error) { throw error }
                omitted += 1
                continue
            }
            if listing.isEmpty, path != start {
                rows.append(.init(path:path,remote:.init(url:target,name:path.last ?? "",isDirectory:true,
                                                          size:nil,createdAt:nil,modifiedAt:nil,etag:nil),match:[.empty]))
            }
            for e in listing {
                guard let relative = try? BrowserSafety.relative(e.url,endpoint:c.endpoint), relative == path + [e.name],
                      IndexHit(parts:relative,directory:e.isDirectory,size:e.size,modified:e.modifiedAt).visible else { continue }
                if e.isDirectory { if recursive { todo.append(relative) } }
                else if rows.count < 10_000 { rows.append(.init(path:relative,remote:e)) }
                else { omitted += 1 }
            }
            try await Task.sleep(for:.milliseconds(120))
        }
        return (candidates(rows.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }), omitted)
    }
}

struct TidyStamp: Codable, Equatable, Sendable {
    let number: UInt64
    let volume: Int32
    let bytes: Int64
    let seconds: Int
    let nanos: Int
    init(_ data: stat) throws {
        guard data.st_mode & S_IFMT == S_IFREG else { throw FileCacheError.unsafe }
        number = data.st_ino; volume = data.st_dev; bytes = data.st_size
        seconds = data.st_mtimespec.tv_sec; nanos = data.st_mtimespec.tv_nsec
    }
    static func read(_ file: URL) throws -> Self {
        var data = stat()
        guard lstat(file.path,&data) == 0 else { throw DAVFileError.stale }
        return try Self(data)
    }
}

/// Operate on the local File Provider volume so its own version checks, protections, and receipts apply.
struct TidyChange: Identifiable, Codable, Sendable {
    var id = UUID()
    let before: [String]
    let after: [String]
    let version: TidyStamp
    var date = Date()
    var undone: Date?
    var pending = true
    var path: String { after.joined(separator:"/") }
    var undoTitle: String { before.joined(separator:"/") }
    static func validate(_ path: [String]) throws {
        guard IndexHit(parts:path,directory:false,size:0,modified:nil).visible, path.allSatisfy(DropDestinations.validComponent),
              !path.isEmpty else { throw FileCacheError.unsafe }
    }
    private func parent(_ path: [String], root: URL, createLast: Bool) throws -> Int32 {
        let options = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = open(root.path,options)
        guard fd >= 0 else { throw FileCacheError.unsafe }
        for (i,part) in path.dropLast().enumerated() {
            if createLast && i == path.count-2 && mkdirat(fd,part,0o700) != 0 && errno != EEXIST {
                close(fd); throw FileCacheError.unsafe
            }
            let next = openat(fd,part,options)
            close(fd)
            guard next >= 0 else { throw FileCacheError.unsafe }
            fd = next
        }
        return fd
    }
    func perform(in root: URL, undo: Bool) throws {
        let from = undo ? after : before, to = undo ? before : after
        try Self.validate(from); try Self.validate(to)
        guard from != to, let a = from.last, let b = to.last else { throw FileCacheError.unsafe }
        let parentA = try parent(from,root:root,createLast:false)
        defer { close(parentA) }
        var st = stat()
        guard fstatat(parentA,a,&st,AT_SYMLINK_NOFOLLOW) == 0, try TidyStamp(st) == version else { throw DAVFileError.stale }
        let parentB = try parent(to,root:root,createLast:!undo && to.count == from.count+1)
        defer { close(parentB) }
        guard fstatat(parentA,a,&st,AT_SYMLINK_NOFOLLOW) == 0, try TidyStamp(st) == version,
              renameatx_np(parentA,a,parentB,b,UInt32(RENAME_EXCL)) == 0 else {
            throw CloudFailure(tr("文件已变化、重名或正在使用。目标未被覆盖。"))
        }
    }
}

enum TidyLog {
    static func location(_ account: String) -> URL {
        let key = SHA256.hash(data:Data(account.utf8)).map { String(format:"%02x",$0) }.joined()
        return FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0]
            .appendingPathComponent("KCloud+/LocalOperations/\(key).json")
    }
    static func load(_ account: String) throws -> [TidyChange] {
        let path = location(account)
        guard FileManager.default.fileExists(atPath:path.path) else { return [] }
        return try JSONDecoder().decode([TidyChange].self,from:Data(contentsOf:path))
    }
    static func save(_ rows: [TidyChange], _ account: String) throws {
        let file = location(account)
        try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true,
                                                attributes:[.posixPermissions:0o700])
        try JSONEncoder().encode(rows).write(to:file,options:.atomic)
    }
}
