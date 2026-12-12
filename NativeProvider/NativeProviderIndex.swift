import CryptoKit
import FileProvider
import Foundation
import SQLite3

private let sqlTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// UUIDs identify provider items. Paths live only in the extension's per-domain SQLite index.
final class NativeProviderIndex: @unchecked Sendable {
    private static let snapshotLock = NSLock()
    private let account: String
    private let base: URL?
    init(account: String, base: URL? = nil) { self.account = account; self.base = base }

    private var directory: URL {
        let name = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
        return (base ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])
            .appendingPathComponent("ProviderIndex", isDirectory: true).appendingPathComponent(name, isDirectory: true)
    }
    private func database<T>(_ work: (OpaquePointer) throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var raw: OpaquePointer?
        let opened = sqlite3_open_v2(directory.appendingPathComponent("index.sqlite").path, &raw,
                                     SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard let db = raw else { throw storageError }
        defer { sqlite3_close(db) }
        guard opened == SQLITE_OK else { throw storageError }
        sqlite3_busy_timeout(db, 8_000)
        guard sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS nodes(id TEXT PRIMARY KEY,path TEXT UNIQUE NOT NULL,entry TEXT NOT NULL); CREATE TABLE IF NOT EXISTS visited(id TEXT PRIMARY KEY,checked REAL NOT NULL); BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { throw storageError }
        do {
            let value = try work(db)
            guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else { throw storageError }
            return value
        } catch { sqlite3_exec(db, "ROLLBACK", nil, nil, nil); throw error }
    }

    private var storageError: NSError { NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                                     userInfo: [NSLocalizedDescriptionKey: "不能访问访达位置的本地索引。"]) }

    private func rows(_ db: OpaquePointer, _ sql: String, _ arguments: [String] = []) throws -> [[String]] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw storageError }
        defer { sqlite3_finalize(stmt) }
        for (i, value) in arguments.enumerated() {
            guard sqlite3_bind_text(stmt, Int32(i + 1), value, -1, sqlTransient) == SQLITE_OK else { throw storageError }
        }
        var result: [[String]] = []
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_DONE: return result
            case SQLITE_ROW:
                result.append((0..<sqlite3_column_count(stmt)).map { sqlite3_column_text(stmt, $0).map { String(cString: $0) } ?? "" })
            default: throw storageError
            }
        }
    }

    private func key(_ url: URL, endpoint: URL) throws -> String {
        try DAVFiles.validateTarget(url, under: endpoint)
        func components(_ url: URL) -> [String] {
            URLComponents(url: url, resolvingAgainstBaseURL: false)!.percentEncodedPath.split(separator: "/").map { String($0).removingPercentEncoding! }
        }
        return components(url).dropFirst(components(endpoint).count).joined(separator: "/")
    }
    private func remote(_ path: String, endpoint: URL) throws -> URL {
        let url = path.split(separator: "/").reduce(endpoint) { $0.appendingPathComponent(String($1), isDirectory: false) }
        try DAVFiles.validateTarget(url, under: endpoint)
        return url
    }
    private func id(_ db: OpaquePointer, path: String) throws -> NSFileProviderItemIdentifier {
        if path.isEmpty { return .rootContainer }
        guard let value = try rows(db, "SELECT id FROM nodes WHERE path=?", [path]).first?.first else {
            throw NSFileProviderError(.noSuchItem)
        }
        return .init(value)
    }
    private func path(_ db: OpaquePointer, id: NSFileProviderItemIdentifier) throws -> String {
        if id == .rootContainer { return "" }
        guard let value = try rows(db, "SELECT path FROM nodes WHERE id=?", [id.rawValue]).first?.first else {
            throw NSFileProviderError(.noSuchItem)
        }
        return value
    }
    func cachedEntry(for identifier: NSFileProviderItemIdentifier) throws -> (parent: NSFileProviderItemIdentifier, entry: DAVEntry)? {
        try database { db in
            guard let row = try rows(db, "SELECT path,entry FROM nodes WHERE id=? AND entry<>''", [identifier.rawValue]).first else {
                return nil
            }
            let parent = row[0].split(separator: "/").dropLast().joined(separator: "/")
            return (try id(db, path: parent), try JSONDecoder().decode(DAVEntry.self, from: Data(row[1].utf8)))
        }
    }

    func isKnownFile(_ id: NSFileProviderItemIdentifier) throws -> Bool {
        guard id != .rootContainer else { return false }
        return try database { db in
            guard let value = try rows(db, "SELECT entry FROM nodes WHERE id=? AND entry<>''", [id.rawValue]).first?.first else { return false }
            return try !JSONDecoder().decode(DAVEntry.self, from: Data(value.utf8)).isDirectory
        }
    }
    func url(for id: NSFileProviderItemIdentifier, endpoint: URL) throws -> URL {
        try database { try remote(path($0, id: id), endpoint: endpoint) }
    }

    /// Match an observed remote listing without enrolling new items in Finder's working set.
    func offlineChildIDs(in directory: URL, parent: NSFileProviderItemIdentifier, endpoint: URL) throws -> [String: NSFileProviderItemIdentifier] {
        try database { db in
            let name = try key(directory, endpoint: endpoint)
            guard try path(db, id: parent) == name else { throw DAVFileError.stale }
            let prefix = name.isEmpty ? "" : name + "/"
            let result = try rows(db, """
                SELECT substr(path,length(?)+1),id FROM nodes
                WHERE entry<>'' AND substr(path,1,length(?))=? AND instr(substr(path,length(?)+1),'/')=0
                """, [prefix, prefix, prefix, prefix])
            return Dictionary(result.map { ($0[0], NSFileProviderItemIdentifier($0[1])) }, uniquingKeysWith: { a, _ in a })
        }
    }

    func remember(_ entries: [DAVEntry], endpoint: URL, completeDirectory: URL? = nil) throws -> [(NSFileProviderItemIdentifier, NSFileProviderItemIdentifier, DAVEntry)] {
        try database { db in
            var result: [(NSFileProviderItemIdentifier, NSFileProviderItemIdentifier, DAVEntry)] = []
            var seen = Set<String>()
            var parents: [String: NSFileProviderItemIdentifier] = ["": .rootContainer]
            for entry in entries {
                try Task.checkCancellation()
                let p = try key(entry.url, endpoint: endpoint)
                guard !p.isEmpty else { continue }
                seen.insert(p)
                let json = String(decoding: try JSONEncoder().encode(entry), as: UTF8.self)
                guard let value = try rows(db, "INSERT INTO nodes(id,path,entry) VALUES(?,?,?) ON CONFLICT(path) DO UPDATE SET entry=excluded.entry RETURNING id",
                                           [UUID().uuidString, p, json]).first?.first else { throw storageError }
                let parent = p.split(separator: "/").dropLast().joined(separator: "/")
                let parentID = try parents[parent] ?? id(db, path: parent)
                parents[parent] = parentID
                result.append((.init(value), parentID, entry))
            }
            if let dir = completeDirectory {
                let parent = try key(dir, endpoint:endpoint)
                let directoryID = try id(db, path: parent).rawValue
                _ = try rows(db, "INSERT INTO visited(id,checked) VALUES(?,?) ON CONFLICT(id) DO UPDATE SET checked=excluded.checked",
                             [directoryID, String(Date().timeIntervalSince1970)])
                let prefix = parent.isEmpty ? "" : parent + "/"
                let children = try rows(db, "SELECT path FROM nodes WHERE entry<>'' AND substr(path,1,length(?))=? AND instr(substr(path,length(?)+1),'/')=0", [prefix,prefix,prefix])
                for child in children.map({ $0[0] }) where !seen.contains(child) {
                    // Keep stable IDs through transient, eventually consistent omissions.
                    _ = try rows(db, "UPDATE nodes SET entry='' WHERE path=? OR substr(path,1,length(?))=?", [child,child+"/",child+"/"])
                }
            }
            return result
        }
    }

    /// Refresh a small rotating set of previously viewed directories when Finder polls the working set.
    func dueDirectories(endpoint: URL, now: Date = Date(), preferred: [NSFileProviderItemIdentifier] = []) throws -> [(NSFileProviderItemIdentifier, URL)] {
        try database { db in
            let cutoff = String(now.addingTimeInterval(-60).timeIntervalSince1970)
            var values: [[String]] = []
            var selected: Set<String> = []
            // Keep two active Finder locations responsive, with at least one slot always available
            // for the oldest previously seen directory. File presenters aren't in the visited table.
            for id in preferred.prefix(20) {
                guard selected.insert(id.rawValue).inserted else { continue }
                if let row = try rows(db, "SELECT n.id,n.path FROM visited v JOIN nodes n ON n.id=v.id WHERE n.id=? AND n.entry<>'' AND v.checked<?",
                                      [id.rawValue, cutoff]).first {
                    values.append(row)
                    if values.count == 2 { break }
                }
            }
            let oldest = try rows(db, """
                SELECT v.id,coalesce(n.path,'') FROM visited AS v LEFT JOIN nodes AS n ON n.id=v.id
                WHERE v.checked < ? AND (v.id=? OR n.entry<>'') ORDER BY v.checked ASC,v.id ASC LIMIT 3
                """, [cutoff, NSFileProviderItemIdentifier.rootContainer.rawValue])
            let priority = Set(values.map { $0[0] })
            values += oldest.filter { !priority.contains($0[0]) }.prefix(3 - values.count)
            // Reserve the rotation before networking. A forbidden, slow or temporarily offline folder
            // cannot permanently occupy the first slot and starve the other visited directories.
            for row in values {
                _ = try rows(db, "UPDATE visited SET checked=? WHERE id=?", [String(now.timeIntervalSince1970), row[0]])
            }
            return try values.map { (.init($0[0]), try remote($0[1], endpoint: endpoint)) }
        }
    }

    func ancestors(of identifier: NSFileProviderItemIdentifier) throws -> [NSFileProviderItemIdentifier] {
        try database { db in
            var p = try path(db,id:identifier)
            var chain = [identifier]
            while !p.isEmpty {
                p = p.split(separator:"/").dropLast().joined(separator:"/")
                chain.append(try id(db,path:p))
            }
            return chain
        }
    }

    /// A DAV child can appear before its Finder ID is published. Look it up
    /// by the current root, never allocate a synthetic ID or follow a stale path.
    func offlineIDs(root: NSFileProviderItemIdentifier, relative: [String]) throws -> [String: NSFileProviderItemIdentifier] {
        try database { db in
            let base = try path(db, id: root)
            guard !base.isEmpty else { throw DAVFileError.invalidPath }
            var found: [String: NSFileProviderItemIdentifier] = [:]
            for begin in stride(from: 0, to: relative.count, by: 250) {
                try Task.checkCancellation()
                let batch = relative[begin..<min(relative.count,begin + 250)].filter {
                    !$0.isEmpty && !$0.split(separator: "/", omittingEmptySubsequences: false).contains { $0.isEmpty || $0 == "." || $0 == ".." }
                }.map { base + "/" + $0 }
                guard !batch.isEmpty else { continue }
                let marks = Array(repeating:"?", count:batch.count).joined(separator:",")
                for row in try rows(db, "SELECT path,id FROM nodes WHERE entry<>'' AND path IN (" + marks + ")", batch) {
                    found[String(row[0].dropFirst(base.count + 1))] = NSFileProviderItemIdentifier(row[1])
                }
            }
            return found
        }
    }

    /// Keyset pagination avoids loading the entire working set and releases SQLite
    /// between pages, so a user search never holds a transaction while calling XPC.
    func searchPage(after path: String, limit: Int = 256) throws -> [(String, String, DAVEntry)] {
        try database { db in
            let page = try rows(db, "SELECT id,path,entry FROM nodes WHERE entry<>'' AND path>? ORDER BY path LIMIT ?",
                                [path, String(min(512, max(1, limit)))])
            return try page.map { row in
                try Task.checkCancellation()
                return (row[0], row[1], try JSONDecoder().decode(DAVEntry.self, from: Data(row[2].utf8)))
            }
        }
    }

    func known(endpoint: URL) throws -> [(NSFileProviderItemIdentifier, NSFileProviderItemIdentifier, DAVEntry)] {
        try database { db in
            let all = try rows(db,"SELECT id,path,entry FROM nodes WHERE entry<>''")
            let ids = Dictionary(uniqueKeysWithValues: all.map { ($0[1], NSFileProviderItemIdentifier($0[0])) })
            return try all.compactMap { row in
                try Task.checkCancellation()
                let stored = try JSONDecoder().decode(DAVEntry.self, from: Data(row[2].utf8))
                let p = row[1].split(separator:"/")
                guard let last = p.last else { return nil }
                let entry = DAVEntry(url: try remote(row[1],endpoint:endpoint), name:String(last), isDirectory:stored.isDirectory,
                                     size:stored.size, createdAt:stored.createdAt, modifiedAt:stored.modifiedAt, etag:stored.etag)
                let parent = p.dropLast().joined(separator: "/")
                guard let parentID = parent.isEmpty ? .rootContainer : ids[parent] else { return nil }
                return (.init(row[0]), parentID, entry)
            }
        }
    }

    private func verificationTables(_ db: OpaquePointer) throws {
        let sql = """
            CREATE TABLE IF NOT EXISTS uploadIdentity(nodeID TEXT PRIMARY KEY, baseline TEXT, originalPath TEXT, firstMove REAL, lastMove REAL);
            CREATE TRIGGER IF NOT EXISTS discardUploadIdentity AFTER DELETE ON nodes BEGIN DELETE FROM uploadIdentity WHERE nodeID=OLD.id; END;
            CREATE TABLE IF NOT EXISTS renameReceipt(nodeID TEXT PRIMARY KEY, path TEXT NOT NULL, previous TEXT NOT NULL, current TEXT NOT NULL, stamp REAL NOT NULL);
            CREATE TRIGGER IF NOT EXISTS discardRenameReceipt AFTER DELETE ON nodes BEGIN DELETE FROM renameReceipt WHERE nodeID=OLD.id; END;
            CREATE TABLE IF NOT EXISTS verifyTickets(token TEXT PRIMARY KEY, nodeID TEXT NOT NULL, issued REAL NOT NULL);
            CREATE TABLE IF NOT EXISTS folderTicketPurpose(token TEXT PRIMARY KEY, purpose TEXT NOT NULL);
            CREATE TRIGGER IF NOT EXISTS discardFolderPurpose AFTER DELETE ON verifyTickets BEGIN DELETE FROM folderTicketPurpose WHERE token=OLD.token; END;
            """
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw storageError }
    }

    // A DAV MOVE changes the ETag and timestamps on 123. A second structural
    // change can arrive against Finder's pre-MOVE content version. Only bridge
    // the precise version pair issued by this Mac, for this id and this path.
    func rememberRename(_ id: NSFileProviderItemIdentifier, at url: URL, endpoint: URL,
                        from previous: Data, to current: Data, now: Date = Date()) throws {
        try database { db in
            try verificationTables(db)
            let name = try key(url, endpoint: endpoint)
            guard !name.isEmpty, try path(db, id: id) == name else { throw DAVFileError.stale }
            _ = try rows(db, "DELETE FROM renameReceipt WHERE stamp < ? OR nodeID=?",
                         [String(now.timeIntervalSince1970 - 900), id.rawValue])
            _ = try rows(db, "INSERT INTO renameReceipt(nodeID,path,previous,current,stamp) VALUES(?,?,?,?,?)",
                         [id.rawValue, name, previous.base64EncodedString(), current.base64EncodedString(), String(now.timeIntervalSince1970)])
        }
    }
    func followsRename(_ id: NSFileProviderItemIdentifier, at url: URL, endpoint: URL,
                       base: Data, live: Data, now: Date = Date()) throws -> Bool {
        guard !base.isEmpty, !live.isEmpty, base != live else { return false }
        return try database { db in
            try verificationTables(db)
            let name = try key(url, endpoint: endpoint)
            let record = try rows(db, """
                SELECT r.stamp FROM renameReceipt r JOIN nodes n ON n.id=r.nodeID
                WHERE n.id=? AND n.path=? AND n.path=r.path AND r.previous=? AND r.current=?
                """, [id.rawValue, name, base.base64EncodedString(), live.base64EncodedString()])
            guard let value = record.first?.first, let recorded = Double(value) else { return false }
            return (0...900).contains(now.timeIntervalSince1970 - recorded)
        }
    }

    func recordUpload(_ proof: UploadFingerprint, for id: NSFileProviderItemIdentifier) throws {
        let value = UploadBaseline(fingerprint: proof, uploadedAt: Date())
        let json = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        try database { db in
            try verificationTables(db)
            _ = try path(db, id: id)
            _ = try rows(db, "DELETE FROM renameReceipt WHERE nodeID=?", [id.rawValue])
            _ = try rows(db, "INSERT INTO uploadIdentity(nodeID,baseline) VALUES(?,?) ON CONFLICT(nodeID) DO UPDATE SET baseline=excluded.baseline", [id.rawValue, json])
        }
    }

    func uploadBaseline(for id: NSFileProviderItemIdentifier) throws -> UploadBaseline? {
        try database { db in
            try verificationTables(db)
            guard let json = try rows(db, "SELECT baseline FROM uploadIdentity WHERE nodeID=?", [id.rawValue]).first?.first,
                  !json.isEmpty else { return nil }
            return try JSONDecoder().decode(UploadBaseline.self, from: Data(json.utf8))
        }
    }

    func issuePinTicket(_ items: [NSFileProviderItemIdentifier], now: Date = Date()) throws -> UUID {
        try database { db in
            guard !items.isEmpty, items.allSatisfy({ ![.rootContainer, .workingSet, .trashContainer].contains($0) }) else {
                throw CocoaError(.featureUnsupported)
            }
            let token = UUID()
            let data = try JSONEncoder().encode(items.map(\.rawValue))
            _ = try rows(db, "CREATE TABLE IF NOT EXISTS pinTickets(token TEXT PRIMARY KEY,items TEXT NOT NULL,issued REAL NOT NULL)")
            _ = try rows(db, "DELETE FROM pinTickets WHERE issued < ?", [String(now.addingTimeInterval(-900).timeIntervalSince1970)])
            _ = try rows(db, "INSERT INTO pinTickets VALUES(?,?,?)", [token.uuidString, String(decoding: data, as: UTF8.self), String(now.timeIntervalSince1970)])
            return token
        }
    }

    func pinTicketItems(_ token: UUID, consume: Bool, now: Date = Date()) throws -> [NSFileProviderItemIdentifier] {
        try database { db in
            guard let value = try rows(db, "SELECT items FROM pinTickets WHERE token=? AND issued>=?",
                [token.uuidString, String(now.addingTimeInterval(-900).timeIntervalSince1970)]).first?.first else {
                throw NSFileProviderError(.noSuchItem)
            }
            if consume { _ = try rows(db, "DELETE FROM pinTickets WHERE token=?", [token.uuidString]) }
            return try JSONDecoder().decode([String].self, from: Data(value.utf8)).map { NSFileProviderItemIdentifier($0) }
        }
    }

    func issueVerification(for id: NSFileProviderItemIdentifier, purpose: String = "verify", now: Date = Date()) throws -> UUID {
        try database { db in
            try verificationTables(db)
            guard ["verify", "watchfolder", "scanfolder", "copypath", "fileinfo"].contains(purpose),
                  let entry = try rows(db, "SELECT entry FROM nodes WHERE id=? AND entry<>''", [id.rawValue]).first?.first,
                  try ["copypath", "fileinfo"].contains(purpose) || JSONDecoder().decode(DAVEntry.self, from: Data(entry.utf8)).isDirectory == (purpose != "verify") else { throw NSFileProviderError(.noSuchItem) }
            _ = try rows(db, "DELETE FROM verifyTickets WHERE issued < ?", [String(now.addingTimeInterval(-600).timeIntervalSince1970)])
            let token = UUID()
            _ = try rows(db, "INSERT INTO verifyTickets VALUES(?,?,?)", [token.uuidString, id.rawValue, String(now.timeIntervalSince1970)])
            if purpose != "verify" {
                _ = try rows(db, "INSERT INTO folderTicketPurpose VALUES(?,?)", [token.uuidString, purpose])
            }
            return token
        }
    }

    func consumeVerification(_ token: UUID, endpoint: URL, now: Date = Date()) throws -> FinderVerificationTarget {
        try database { db in
            try verificationTables(db)
            guard let row = try rows(db, """
                SELECT n.path,u.baseline,u.originalPath,u.firstMove,u.lastMove,coalesce(p.purpose,'verify'),t.nodeID FROM verifyTickets t
                LEFT JOIN folderTicketPurpose p ON t.token=p.token
                JOIN nodes n ON n.id=t.nodeID LEFT JOIN uploadIdentity u ON u.nodeID=n.id
                WHERE t.token=? AND t.issued>=?
                """, [token.uuidString, String(now.addingTimeInterval(-600).timeIntervalSince1970)]).first else { throw NSFileProviderError(.noSuchItem) }
            _ = try rows(db, "DELETE FROM verifyTickets WHERE token=?", [token.uuidString])
            return try FinderVerificationTarget(remote: remote(row[0], endpoint: endpoint),
                baseline: row[1].isEmpty ? nil : JSONDecoder().decode(UploadBaseline.self, from: Data(row[1].utf8)),
                previousPath: row[2].isEmpty ? nil : remote(row[2], endpoint: endpoint),
                firstMovedAt: Double(row[3]).map(Date.init(timeIntervalSince1970:)),
                lastMovedAt: Double(row[4]).map(Date.init(timeIntervalSince1970:)), purpose: row[5], itemID: row[6])
        }
    }

    func relocate(_ id: NSFileProviderItemIdentifier, to url: URL, endpoint: URL) throws {
        try database { db in
            let old = try path(db,id:id)
            let new = try key(url,endpoint:endpoint)
            guard !old.isEmpty, !new.isEmpty, old != new, !new.hasPrefix(old + "/") else { throw DAVFileError.invalidPath }
            _ = try rows(db,"DELETE FROM nodes WHERE path=? OR substr(path,1,length(?))=?",[new,new+"/",new+"/"])
            try verificationTables(db)
            let date = String(Date().timeIntervalSince1970)
            _ = try rows(db, """
                INSERT INTO uploadIdentity(nodeID,originalPath,firstMove,lastMove)
                SELECT id,path,?,? FROM nodes WHERE path=? OR substr(path,1,length(?))=?
                ON CONFLICT(nodeID) DO UPDATE SET originalPath=coalesce(originalPath,excluded.originalPath),
                    firstMove=coalesce(firstMove,excluded.firstMove), lastMove=excluded.lastMove
                """, [date,date,old,old+"/",old+"/"])
            _ = try rows(db,"UPDATE nodes SET path=? || substr(path,length(?)+1) WHERE path=? OR substr(path,1,length(?))=?",
                         [new,old,old,old+"/",old+"/"])
        }
    }
    func forget(_ id: NSFileProviderItemIdentifier) throws {
        try database { db in
            let old = try path(db,id:id)
            guard !old.isEmpty else { throw DAVFileError.invalidPath }
            _ = try rows(db,"DELETE FROM nodes WHERE path=? OR substr(path,1,length(?))=?",[old,old+"/",old+"/"])
        }
    }

    func saveSnapshot(_ versions: [String:String], in scope: NSFileProviderItemIdentifier) throws -> NSFileProviderSyncAnchor {
        Self.snapshotLock.lock()
        defer { Self.snapshotLock.unlock() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(versions)
        let name = SHA256.hash(data: data).map { String(format: "%02x",$0) }.joined()
        let dir = snapshotDirectory(scope)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories:true, attributes:[.posixPermissions:0o700])
        let dest = dir.appendingPathComponent(name)
        let current = dir.appendingPathComponent("latest")
        let digest = Data(name.utf8)
        if FileManager.default.fileExists(atPath: dest.path), (try? Data(contentsOf: current)) == digest {
            return NSFileProviderSyncAnchor(digest)
        }
        if !FileManager.default.fileExists(atPath:dest.path) {
            let stored = data.count > 64 * 1024 ? Data("KCS1".utf8) + (try (data as NSData).compressed(using: .lzfse) as Data) : data
            try stored.write(to: dest, options: .atomic)
        }
        try digest.write(to:current,options:.atomic)
        let held = Set(recentlyIssued(in: dir))
        let old = try FileManager.default.contentsOfDirectory(at:dir,includingPropertiesForKeys:[.contentModificationDateKey])
            .filter { $0.lastPathComponent.utf8.count == 64 && !held.contains($0.lastPathComponent) && $0 != dest }
            .sorted { ((try? $0.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate) ?? .distantPast) >
                      ((try? $1.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
        for stale in old.dropFirst(6) { try? FileManager.default.removeItem(at:stale) }
        return NSFileProviderSyncAnchor(Data(name.utf8))
    }
    private func snapshotDirectory(_ scope: NSFileProviderItemIdentifier) -> URL {
        let key = SHA256.hash(data:Data(scope.rawValue.utf8)).map{String(format:"%02x",$0)}.joined()
        return directory.appendingPathComponent("Snapshots/" + key, isDirectory:true)
    }
    private func recentlyIssued(in dir: URL) -> [String] {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("issued")),
              let values = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return values
    }
    /// Keep the anchors actually handed to or presented by the OS. Frequent ordinary listings
    /// can produce many snapshots while a sleeping indexer still needs its previous baseline.
    func protect(_ anchor: NSFileProviderSyncAnchor, in scope: NSFileProviderItemIdentifier) {
        let value = String(decoding: anchor.rawValue, as: UTF8.self)
        guard value.utf8.count == 64, value.allSatisfy(\.isHexDigit) else { return }
        Self.snapshotLock.lock()
        defer { Self.snapshotLock.unlock() }
        let dir = snapshotDirectory(scope)
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent(value).path) else { return }
        let prior = recentlyIssued(in: dir)
        guard prior.first != value else { return }
        let held = [value] + prior.filter { $0 != value }.prefix(7)
        try? JSONEncoder().encode(held).write(to: dir.appendingPathComponent("issued"), options: .atomic)
    }
    func latest(_ scope: NSFileProviderItemIdentifier) -> NSFileProviderSyncAnchor {
        let result = NSFileProviderSyncAnchor((try? Data(contentsOf:snapshotDirectory(scope).appendingPathComponent("latest"))) ?? Data())
        protect(result, in: scope)
        return result
    }
    func snapshot(_ anchor: NSFileProviderSyncAnchor, in scope: NSFileProviderItemIdentifier) throws -> [String:String] {
        if anchor.rawValue.isEmpty { return [:] }
        let name = String(decoding:anchor.rawValue,as:UTF8.self)
        guard name.count == 64, name.allSatisfy(\.isHexDigit),
              let stored = try? Data(contentsOf:snapshotDirectory(scope).appendingPathComponent(name)) else { throw NSFileProviderError(.syncAnchorExpired) }
        let data: Data
        if stored.starts(with: Data("KCS1".utf8)) {
            guard let plain = try? (Data(stored.dropFirst(4)) as NSData).decompressed(using: .lzfse) else {
                throw NSFileProviderError(.syncAnchorExpired)
            }
            data = plain as Data
        } else { data = stored }
        guard let result = try? JSONDecoder().decode([String:String].self, from: data) else { throw NSFileProviderError(.syncAnchorExpired) }
        protect(anchor, in: scope)
        return result
    }
}
