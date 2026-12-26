import CryptoKit
import FileProvider
import Foundation
import SQLite3

private let sqlTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// UUIDs identify provider items. Paths live only in the extension's per-domain SQLite index.
final class NativeProviderIndex: @unchecked Sendable {
    private static let snapshotLock = NSLock()
    private let schemaLock = NSLock()
    private var schemaReady = false
    private let account: String
    private let base: URL?
    init(account: String, base: URL? = nil) { self.account = account; self.base = base }

    private var directory: URL {
        let name = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
        return (base ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])
            .appendingPathComponent("ProviderIndex", isDirectory: true).appendingPathComponent(name, isDirectory: true)
    }
    private func database<T>(writing: Bool = true, _ work: (OpaquePointer) throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var raw: OpaquePointer?
        let opened = sqlite3_open_v2(directory.appendingPathComponent("index.sqlite").path, &raw,
                                     SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard let db = raw else { throw storageError }
        defer { sqlite3_close(db) }
        guard opened == SQLITE_OK else { throw storageError }
        sqlite3_busy_timeout(db, 8_000)
        // A working-set enumeration can span hundreds of thousands of rows.
        // Readers use snapshots and never take the only writer reservation.
        try schemaLock.withLock {
            guard !schemaReady else { return }
            guard sqlite3_exec(db, """
                PRAGMA journal_mode=WAL;
                CREATE TABLE IF NOT EXISTS nodes(id TEXT PRIMARY KEY,path TEXT UNIQUE NOT NULL,entry TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS visited(id TEXT PRIMARY KEY,checked REAL NOT NULL);
                CREATE INDEX IF NOT EXISTS visited_checked ON visited(checked,id);
                \(Self.workingSchema)
                \(Self.directoryProofSchema)
                """, nil, nil, nil) == SQLITE_OK else { throw databaseError(db) }
            schemaReady = true
        }
        guard sqlite3_exec(db, writing ? "BEGIN IMMEDIATE" : "BEGIN DEFERRED", nil, nil, nil) == SQLITE_OK else {
            throw databaseError(db)
        }
        do {
            let value = try work(db)
            guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else { throw databaseError(db) }
            return value
        } catch { sqlite3_exec(db, "ROLLBACK", nil, nil, nil); throw error }
    }

    private func databaseError(_ db: OpaquePointer) -> Error {
        switch sqlite3_errcode(db) {
        case SQLITE_BUSY, SQLITE_LOCKED: return NSFileProviderError(.serverUnreachable)
        case SQLITE_FULL: return CocoaError(.fileWriteOutOfSpace)
        case SQLITE_CORRUPT, SQLITE_NOTADB: return CocoaError(.fileReadCorruptFile)
        default: return storageError
        }
    }

    private var storageError: NSError { NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                                     userInfo: [NSLocalizedDescriptionKey: tr("不能访问访达位置的本地索引。")]) }

    private func rows(_ db: OpaquePointer, _ sql: String, _ arguments: [String] = []) throws -> [[String]] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw databaseError(db) }
        defer { sqlite3_finalize(stmt) }
        for (i, value) in arguments.enumerated() {
            guard sqlite3_bind_text(stmt, Int32(i + 1), value, -1, sqlTransient) == SQLITE_OK else { throw storageError }
        }
        var result: [[String]] = []
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_DONE: return result
            case SQLITE_ROW:
                if result.count % 256 == 0 && sqlite3_stmt_readonly(stmt) != 0 { try Task.checkCancellation() }
                result.append((0..<sqlite3_column_count(stmt)).map { sqlite3_column_text(stmt, $0).map { String(cString: $0) } ?? "" })
            default: throw databaseError(db)
            }
        }
    }

    private func key(_ url: URL, endpoint: URL) throws -> String {
        try DAVFiles.relativeComponents(of: url, under: endpoint).joined(separator: "/")
    }

    private func remote(_ path: String, endpoint: URL) throws -> URL {
        let url = path.isEmpty ? endpoint : endpoint.appendingPathComponent(path, isDirectory: false)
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
    /// A tombstone keeps its path for stable identity, but is not an active
    /// directory. Do not let a late child-only refresh repopulate its subtree.
    private func activeParent(_ db: OpaquePointer, path: String) throws -> NSFileProviderItemIdentifier {
        if path.isEmpty { return .rootContainer }
        guard let row = try rows(db, "SELECT id,entry FROM nodes WHERE path=? AND entry<>''", [path]).first,
              try JSONDecoder().decode(DAVEntry.self, from: Data(row[1].utf8)).isDirectory
        else { throw DAVFileError.stale }
        return .init(row[0])
    }
    private func path(_ db: OpaquePointer, id: NSFileProviderItemIdentifier) throws -> String {
        if id == .rootContainer { return "" }
        guard let value = try rows(db, "SELECT path FROM nodes WHERE id=?", [id.rawValue]).first?.first else {
            throw NSFileProviderError(.noSuchItem)
        }
        return value
    }
    func cachedEntry(for identifier: NSFileProviderItemIdentifier) throws -> (parent: NSFileProviderItemIdentifier, entry: DAVEntry)? {
        try database(writing: false) { db in
            guard let row = try rows(db, "SELECT path,entry FROM nodes WHERE id=? AND entry<>''", [identifier.rawValue]).first else {
                return nil
            }
            let parent = row[0].split(separator: "/").dropLast().joined(separator: "/")
            return (try id(db, path: parent), try JSONDecoder().decode(DAVEntry.self, from: Data(row[1].utf8)))
        }
    }

    func isKnownFile(_ id: NSFileProviderItemIdentifier) throws -> Bool {
        guard id != .rootContainer else { return false }
        return try database(writing: false) { db in
            guard let value = try rows(db, "SELECT entry FROM nodes WHERE id=? AND entry<>''", [id.rawValue]).first?.first else { return false }
            return try !JSONDecoder().decode(DAVEntry.self, from: Data(value.utf8)).isDirectory
        }
    }
    func url(for id: NSFileProviderItemIdentifier, endpoint: URL) throws -> URL {
        try database(writing: false) { try remote(path($0, id: id), endpoint: endpoint) }
    }

    /// Match an observed remote listing without enrolling new items in Finder's working set.
    func offlineChildIDs(in directory: URL, parent: NSFileProviderItemIdentifier, endpoint: URL) throws -> [String: NSFileProviderItemIdentifier] {
        try database(writing: false) { db in
            let name = try key(directory, endpoint: endpoint)
            guard try path(db, id: parent) == name else { throw DAVFileError.stale }
            let prefix = name.isEmpty ? "" : name + "/"
            let result = try rows(db, """
                SELECT substr(path,length(?)+1),id FROM nodes
                WHERE entry<>'' AND path>=? AND path<? AND instr(substr(path,length(?)+1),'/')=0
                """, [prefix, prefix, name.isEmpty ? "\u{10ffff}\u{10ffff}" : name + "0", prefix])
            return Dictionary(result.map { ($0[0], NSFileProviderItemIdentifier($0[1])) }, uniquingKeysWith: { a, _ in a })
        }
    }

    func remember(_ entries: [DAVEntry], endpoint: URL, completeDirectory: URL? = nil,
                  expecting listing: DirectoryRead? = nil,
                  confirmedRemovals: [URL] = []) throws -> [(NSFileProviderItemIdentifier, NSFileProviderItemIdentifier, DAVEntry)] {
        // Validate/encode outside the writer lock. A successful 207 can still
        // contain errors, siblings, or a duplicate path. Never publish a subset.
        let directoryPath = try completeDirectory.map { try key($0, endpoint: endpoint) }
        let absent = try Set(confirmedRemovals.map { Data(try key($0, endpoint: endpoint).utf8) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var seen = Set<String>()
        let prepared = try entries.compactMap { incoming -> (String, String, DAVEntry)? in
            try Task.checkCancellation()
            // A listing, cached page or receipt cannot choose the generation.
            // Its only authority is the previous row in this index transaction.
            var entry = incoming
            entry.directoryGeneration = nil
            let p = try key(entry.url, endpoint: endpoint)
            if let directoryPath {
                guard !p.isEmpty, seen.insert(p).inserted,
                      p.split(separator: "/").dropLast().joined(separator: "/").utf8.elementsEqual(directoryPath.utf8)
                else { throw DAVFileError.malformed }
            }
            guard !p.isEmpty else { return nil }
            return (p, String(decoding: try encoder.encode(entry), as: UTF8.self), entry)
        }
        return try database { db in
            if let listing {
                guard let directoryPath, directoryPath.utf8.elementsEqual(listing.path.utf8),
                      try stillCurrent(db, listing) else { throw DAVFileError.stale }
            }
            var result: [(NSFileProviderItemIdentifier, NSFileProviderItemIdentifier, DAVEntry)] = []
            var parents: [String: NSFileProviderItemIdentifier] = ["": .rootContainer]
            let decoder = JSONDecoder()
            for (p, json, incoming) in prepared {
                try Task.checkCancellation()
                var entry = incoming
                let value: String
                if let old = try rows(db, "SELECT id,entry FROM nodes WHERE path=?", [p]).first {
                    value = old[0]
                    // Older builds wrote JSON without sorted keys. Don't mark the
                    // entire disk dirty on the first few polls after upgrading.
                    if old[1] != json {
                        let prior = old[1].isEmpty ? nil : try? decoder.decode(DAVEntry.self, from: Data(old[1].utf8))
                        if !entry.isDirectory, prior?.isDirectory != false,
                           try hasLiveDescendant(db, p) { throw DAVFileError.stale }
                        if entry.isDirectory {
                            // Never carry a directory's old deletion authority through
                            // a tombstone, an unreadable record or a file-to-folder swap.
                            entry.directoryGeneration = prior?.isDirectory == true ? prior?.directoryGeneration : UUID()
                        }
                        if prior != entry {
                            let stored = entry.directoryGeneration == nil ? json : String(decoding: try encoder.encode(entry), as: UTF8.self)
                            _ = try rows(db, "UPDATE nodes SET entry=? WHERE id=?", [stored, value])
                        }
                    }
                } else {
                    value = UUID().uuidString
                    _ = try rows(db, "INSERT INTO nodes(id,path,entry) VALUES(?,?,?)", [value, p, json])
                }
                let parent = p.split(separator: "/").dropLast().joined(separator: "/")
                let parentID = try parents[parent] ?? activeParent(db, path: parent)
                parents[parent] = parentID
                result.append((.init(value), parentID, entry))
            }
            if let parent = directoryPath {
                let directoryID = try activeParent(db, path: parent).rawValue
                _ = try rows(db, "INSERT INTO visited(id,checked) VALUES(?,?) ON CONFLICT(id) DO UPDATE SET checked=excluded.checked",
                             [directoryID, String(Date().timeIntervalSince1970)])
                let prefix = parent.isEmpty ? "" : parent + "/"
                let children = try rows(db, "SELECT path FROM nodes WHERE entry<>'' AND path>=? AND path<? AND instr(substr(path,length(?)+1),'/')=0", [prefix, parent.isEmpty ? "\u{10ffff}\u{10ffff}" : parent + "0", prefix])
                let exact = Set(seen.map { Data($0.utf8) })
                for child in children.map({ $0[0] }) where !exact.contains(Data(child.utf8)) {
                    try Task.checkCancellation()
                    if listing != nil, !absent.contains(Data(child.utf8)), try hasLiveDescendant(db, child) {
                        // Keep unprobed folders in BOTH the index and Finder's response.
                        guard let row = try rows(db, "SELECT id,entry FROM nodes WHERE path=?", [child]).first,
                              let entry = try? decoder.decode(DAVEntry.self, from: Data(row[1].utf8)),
                              entry.isDirectory else { throw DAVFileError.stale }
                        result.append((.init(row[0]), .init(directoryID), entry))
                        continue
                    }
                    // Keep stable IDs through transient, eventually consistent omissions.
                    _ = try rows(db, "UPDATE nodes SET entry='' WHERE entry<>'' AND (path=? OR (path>=? AND path<?))", [child,child+"/",child+"0"])
                }
            }
            return result
        }
    }

    private func hasLiveDescendant(_ db: OpaquePointer, _ path: String) throws -> Bool {
        try !rows(db, "SELECT 1 FROM nodes WHERE path>=? AND path<? AND entry<>'' LIMIT 1",
                  [path + "/", path + "0"]).isEmpty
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
        try database(writing: false) { db in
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
        try database(writing: false) { db in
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
        try database(writing: false) { db in
            let page = try rows(db, "SELECT id,path,entry FROM nodes WHERE entry<>'' AND path>? ORDER BY path LIMIT ?",
                                [path, String(min(512, max(1, limit)))])
            return try page.map { row in
                try Task.checkCancellation()
                return (row[0], row[1], try JSONDecoder().decode(DAVEntry.self, from: Data(row[2].utf8)))
            }
        }
    }

    func known(endpoint: URL) throws -> [(NSFileProviderItemIdentifier, NSFileProviderItemIdentifier, DAVEntry)] {
        let all = try database(writing: false) { db in
            try rows(db,"SELECT id,path,entry FROM nodes WHERE entry<>''")
        }
        // Release SQLite before URL validation and JSON decoding. Distinct
        // byte paths may compare equal as Swift Strings (NFD/NFC).
        let ids = Dictionary(all.map { (Data($0[1].utf8), NSFileProviderItemIdentifier($0[0])) },
                             uniquingKeysWith: { first, _ in first })
        let decoder = JSONDecoder()
        return try all.compactMap { row in
            try Task.checkCancellation()
            let stored = try decoder.decode(DAVEntry.self, from: Data(row[2].utf8))
            let p = row[1].split(separator:"/")
            guard let last = p.last else { return nil }
            let entry = DAVEntry(url: try remote(row[1],endpoint:endpoint), name:String(last), isDirectory:stored.isDirectory,
                                 size:stored.size, createdAt:stored.createdAt, modifiedAt:stored.modifiedAt, etag:stored.etag,
                                 directoryGeneration: stored.directoryGeneration)
            let parent = p.dropLast().joined(separator: "/")
            guard let parentID = parent.isEmpty ? .rootContainer : ids[Data(parent.utf8)] else { return nil }
            return (.init(row[0]), parentID, entry)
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
            guard !old.isEmpty, !new.isEmpty, old != new, !new.hasPrefix(old + "/"), !old.hasPrefix(new + "/") else { throw DAVFileError.invalidPath }
            _ = try rows(db,"DELETE FROM nodes WHERE path=? OR (path>=? AND path<?)",[new,new+"/",new+"0"])
            try verificationTables(db)
            let date = String(Date().timeIntervalSince1970)
            _ = try rows(db, """
                INSERT INTO uploadIdentity(nodeID,originalPath,firstMove,lastMove)
                SELECT id,path,?,? FROM nodes WHERE path=? OR (path>=? AND path<?)
                ON CONFLICT(nodeID) DO UPDATE SET originalPath=coalesce(originalPath,excluded.originalPath),
                    firstMove=coalesce(firstMove,excluded.firstMove), lastMove=excluded.lastMove
                """, [date,date,old,old+"/",old+"0"])
            _ = try rows(db,"UPDATE nodes SET path=? || substr(path,length(?)+1) WHERE path=? OR (path>=? AND path<?)",
                         [new,old,old,old+"/",old+"0"])
        }
    }
    func forget(_ id: NSFileProviderItemIdentifier) throws {
        try database { db in
            let old = try path(db,id:id)
            guard !old.isEmpty else { throw DAVFileError.invalidPath }
            _ = try rows(db,"DELETE FROM nodes WHERE path=? OR (path>=? AND path<?)",[old,old+"/",old+"0"])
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
        // Rebuild damaged files even if their name and the latest pointer
        // still match the current version map.
        let intact = (try? unpackSnapshot(at: dest)) == data
        if intact, (try? Data(contentsOf: current)) == digest { return NSFileProviderSyncAnchor(digest) }
        if !intact {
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
    private func unpackSnapshot(at file: URL) throws -> Data {
        let stored = try Data(contentsOf: file)
        guard stored.starts(with: Data("KCS1".utf8)) else { return stored }
        return try (Data(stored.dropFirst(4)) as NSData).decompressed(using: .lzfse) as Data
    }

    // A damaged/missing compressed baseline must invalidate the shortcut too.
    // Hashing the on-disk data does not require decoding every node.
    private func snapshotStamp(_ anchor: NSFileProviderSyncAnchor) -> String? {
        guard anchor.rawValue.count == 64, let key = String(data: anchor.rawValue, encoding: .ascii),
              key.allSatisfy(\.isHexDigit),
              let data = try? Data(contentsOf: snapshotDirectory(.workingSet).appendingPathComponent(key))
        else { return nil }
        return Data(SHA256.hash(data: data)).base64EncodedString()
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
        guard name.utf8.count == 64, name.allSatisfy(\.isHexDigit),
              let data = try? unpackSnapshot(at: snapshotDirectory(scope).appendingPathComponent(name))
        else { throw NSFileProviderError(.syncAnchorExpired) }
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == name,
              let result = try? JSONDecoder().decode([String:String].self, from: data) else { throw NSFileProviderError(.syncAnchorExpired) }
        protect(anchor, in: scope)
        return result
    }
}

// The journal is bounded and advisory. Triggers run inside the same transaction as
// every writer, including a second extension instance or an older app build.
// A gap, changed environment or old Finder anchor always takes the full path.
extension NativeProviderIndex {
    private static let workingSchema = """
        CREATE TABLE IF NOT EXISTS working_events(
            seq INTEGER PRIMARY KEY AUTOINCREMENT, item TEXT NOT NULL, prior TEXT, path TEXT);
        CREATE TABLE IF NOT EXISTS working_base(
            slot INTEGER PRIMARY KEY, seq INTEGER NOT NULL, anchor TEXT NOT NULL, context TEXT NOT NULL);
        CREATE TRIGGER IF NOT EXISTS working_insert AFTER INSERT ON nodes BEGIN
            INSERT INTO working_events(item,path) VALUES(NEW.id,NEW.path);
        END;
        CREATE TRIGGER IF NOT EXISTS working_update AFTER UPDATE ON nodes
        WHEN OLD.path IS NOT NEW.path OR OLD.entry IS NOT NEW.entry BEGIN
            INSERT INTO working_events(item,prior,path) VALUES(NEW.id,OLD.path,NEW.path);
        END;
        CREATE TRIGGER IF NOT EXISTS working_delete AFTER DELETE ON nodes BEGIN
            INSERT INTO working_events(item,prior) VALUES(OLD.id,OLD.path);
        END;
        CREATE TRIGGER IF NOT EXISTS working_bound AFTER INSERT ON working_events
        WHEN NEW.seq % 1024 = 0 BEGIN
            DELETE FROM working_events WHERE seq<=NEW.seq-4096;
        END;
        """

    // Keep only the identity of a previously visited folder at the instant
    // its entry becomes a tombstone. Never backfill from a later DAV listing.
    // A matching name might now refer to another directory. The trigger
    // covers older writers too and rolls back with the transaction.
    private static let proofLifetime = 30 * 24 * 60 * 60
    private static let directoryProofSchema = """
        CREATE TABLE IF NOT EXISTS directory_proofs(
            id TEXT PRIMARY KEY, parent TEXT NOT NULL, url TEXT NOT NULL,
            created TEXT NOT NULL, etag TEXT, parentCreated TEXT, parentGeneration TEXT,
            recorded INTEGER NOT NULL);
        CREATE INDEX IF NOT EXISTS directory_proofs_age ON directory_proofs(recorded);
        CREATE TRIGGER IF NOT EXISTS capture_directory_proof BEFORE UPDATE OF entry ON nodes
        WHEN NEW.entry='' AND OLD.entry<>'' AND NEW.path=OLD.path AND OLD.id=NEW.id
            AND EXISTS (SELECT 1 FROM visited WHERE id=OLD.id)
            AND json_valid(OLD.entry) BEGIN
            DELETE FROM directory_proofs WHERE recorded < unixepoch()-\(proofLifetime);
            INSERT OR REPLACE INTO directory_proofs
            SELECT OLD.id, p.id, json_extract(OLD.entry,'$.url'), OLD.entry -> '$.createdAt',
                   json_extract(OLD.entry,'$.etag'), p.entry -> '$.createdAt',
                   json_extract(p.entry,'$.directoryGeneration'), unixepoch()
            FROM nodes p
            WHERE p.path=substr(OLD.path,1,length(OLD.path)-length(json_extract(OLD.entry,'$.name'))-1)
              AND OLD.path=p.path||'/'||json_extract(OLD.entry,'$.name')
              AND json_extract(OLD.entry,'$.isDirectory')=1
              AND json_type(OLD.entry,'$.createdAt') IN ('integer','real')
              AND json_type(OLD.entry,'$.url')='text'
              AND CASE WHEN json_valid(p.entry) THEN json_extract(p.entry,'$.isDirectory')=1 ELSE 0 END;
        END;
        CREATE TRIGGER IF NOT EXISTS invalidate_directory_proof AFTER UPDATE ON nodes
        WHEN OLD.path<>NEW.path OR OLD.id<>NEW.id OR (OLD.entry='' AND NEW.entry<>'') BEGIN
            DELETE FROM directory_proofs WHERE id=OLD.id;
        END;
        CREATE TRIGGER IF NOT EXISTS discard_directory_proof AFTER DELETE ON nodes BEGIN
            DELETE FROM directory_proofs WHERE id=OLD.id;
        END;
        """

    private func revision(_ db: OpaquePointer) throws -> Int64 {
        guard let value = try rows(db, "SELECT coalesce(max(seq),0) FROM working_events").first?.first,
              let result = Int64(value) else { throw storageError }
        return result
    }

    struct DirectoryRead {
        let id: NSFileProviderItemIdentifier
        let path: String
        fileprivate let revision: Int64
    }

    /// A pending folder can be a *downstream* removal reported by an earlier
    /// working set. Its mere presence in the pending set never permits a write.
    struct PendingFolder: Hashable, Sendable {
        let id: String
        let parent: String
        let name: String
        let created: Date?
    }
    struct FolderRepair {
        let listing: DirectoryRead
        let url: URL
        let candidates: [PendingFolder]
        let siblings: [PendingFolder]
        fileprivate let account: String
        fileprivate let etags: [String: String]
        fileprivate let validUntil: Date

        var missingCreationEvidenceCount: Int {
            candidates.filter { $0.created == nil }.count + siblings.filter { $0.created == nil }.count
        }
    }

    /// Only a visited folder whose record disappeared while descendants are
    /// still indexed can trigger repair. Some siblings have never been
    /// materialized by Finder and cannot appear in the pending set.
    func folderRepair(_ pending: [PendingFolder], endpoint: URL) throws -> FolderRepair? {
        guard !pending.isEmpty, pending.count <= 4096, Set(pending.map(\.id)).count == pending.count else { return nil }
        return try database(writing: false) { db in
            let groups = Dictionary(grouping: pending, by: \.parent)
            for parent in groups.keys.sorted() {
                try Task.checkCancellation()
                guard let group = groups[parent], let root = try rows(db,
                      "SELECT path,entry FROM nodes WHERE id=? AND entry<>''", [parent]).first,
                      !root[0].isEmpty else { continue }
                let parentEntry = try JSONDecoder().decode(DAVEntry.self, from: Data(root[1].utf8))
                guard parentEntry.isDirectory else { continue }
                let parentPath = root[0]
                var chain = parentPath.split(separator: "/")
                var valid = true
                while chain.count > 1 {
                    chain.removeLast()
                    guard let json = try rows(db, "SELECT entry FROM nodes WHERE path=? AND entry<>''",
                                              [chain.joined(separator: "/")]).first?.first,
                          try JSONDecoder().decode(DAVEntry.self, from: Data(json.utf8)).isDirectory else { valid = false; break }
                }
                guard valid else { continue }
                var etags = [String: String]()
                let now = Date()
                // The provider cancels its entire check at 45 seconds. An old
                // plan cannot be reused for a subsequent check after sleep.
                var validUntil = now.addingTimeInterval(45)
                let lifetime = TimeInterval(Self.proofLifetime)
                func verified(_ folder: PendingFolder) throws -> PendingFolder {
                    // A missing Finder creation date is common on downstream
                    // operations. Use a prior observation, never the new listing.
                    // If both exist, they must agree.
                    guard let proof = try rows(db, """
                        SELECT parent,url,created,etag,parentCreated,parentGeneration,recorded
                        FROM directory_proofs WHERE id=?
                        """, [folder.id]).first else { return folder }
                    let unknown = PendingFolder(id: folder.id, parent: parent, name: folder.name, created: nil)
                    guard proof[0] == parent, let url = URL(string: proof[1]),
                          let path = try? key(url, endpoint: endpoint),
                          path.utf8.elementsEqual((parentPath + "/" + folder.name).utf8),
                          let seconds = Double(proof[2]), seconds.isFinite,
                          Double(proof[4]) == parentEntry.createdAt?.timeIntervalSinceReferenceDate,
                          proof[5] == (parentEntry.directoryGeneration?.uuidString ?? ""),
                          let recorded = Double(proof[6]),
                          (0..<lifetime).contains(now.timeIntervalSince1970 - recorded)
                    else { return unknown }
                    let original = Date(timeIntervalSinceReferenceDate: seconds)
                    if let supplied = folder.created, supplied != original { return unknown }
                    if !proof[3].isEmpty { etags[folder.id] = proof[3] }
                    validUntil = min(validUntil, Date(timeIntervalSince1970: recorded + lifetime))
                    return .init(id: folder.id, parent: parent, name: folder.name, created: original)
                }
                var broken = false
                var candidates = [PendingFolder]()
                for folder in group {
                    try Task.checkCancellation()
                    guard !folder.name.isEmpty, ![".", ".."].contains(folder.name),
                          !folder.name.contains("/"), !folder.name.contains("\0"),
                          let old = try rows(db, """
                              SELECT n.path FROM nodes n JOIN visited v ON n.id=v.id
                              WHERE n.id=? AND n.entry=''
                              """, [folder.id]).first?.first,
                          old.utf8.elementsEqual((parentPath + "/" + folder.name).utf8) else { continue }
                    candidates.append(try verified(folder))
                    if !broken {
                        broken = try !rows(db, "SELECT 1 FROM nodes WHERE path>=? AND path<? AND entry<>'' LIMIT 1",
                                           [old+"/", old+"0"]).isEmpty
                    }
                }
                if broken {
                    // A valid pending group also lets us check *direct* sibling
                    // links with live children. Require the same previous visit,
                    // exact path and positive remote confirmation as above.
                    // Empty unrelated tombstones must stay untouched.
                    let prefix = parentPath + "/"
                    let pendingIDs = Set(pending.map(\.id))
                    let siblings = try rows(db, """
                        SELECT n.id,n.path FROM nodes n JOIN visited v ON n.id=v.id
                        WHERE n.entry='' AND n.path>=? AND n.path<?
                          AND instr(substr(n.path,length(?)+1),'/')=0
                          AND EXISTS (SELECT 1 FROM nodes d WHERE d.path>=n.path||'/'
                              AND d.path<n.path||'0' AND d.entry<>'')
                        LIMIT 4097
                        """, [prefix, parentPath+"0", prefix])
                    guard siblings.count <= 4096 else { continue }
                    var unlinked = [PendingFolder]()
                    for row in siblings where !pendingIDs.contains(row[0]) {
                        let name = String(row[1].dropFirst(prefix.count))
                        guard !name.isEmpty, ![".", ".."].contains(name), !name.contains("\0"),
                              row[1].utf8.elementsEqual((prefix + name).utf8) else { continue }
                        unlinked.append(try verified(.init(id: row[0], parent: parent, name: name, created: nil)))
                    }
                    guard candidates.count + unlinked.count <= 4096 else { continue }
                    let read = DirectoryRead(id: .init(parent), path: parentPath, revision: try revision(db))
                    return FolderRepair(listing: read, url: try remote(parentPath, endpoint: endpoint),
                                        candidates: candidates, siblings: unlinked, account: account,
                                        etags: etags, validUntil: validUntil)
                }
            }
            return nil
        }
    }

    /// Positive observations only. Never use the absence of another path in a
    /// repair listing to remove a node, forget a child or allocate an identity.
    @discardableResult
    func restoreFolders(_ plan: FolderRepair, listed: [DAVEntry], endpoint: URL) throws -> Int {
        let parent = plan.listing.path
        guard account == plan.account,
              try key(plan.url, endpoint: endpoint).utf8.elementsEqual(parent.utf8) else { throw DAVFileError.stale }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var byName = [Data: DAVEntry]()
        var seen = Set<String>()
        for entry in listed {
            try Task.checkCancellation()
            let canonical = entry.name.folding(options: [.caseInsensitive,.widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            guard !entry.name.isEmpty, !entry.name.contains("/"), seen.insert(canonical).inserted,
                  try key(entry.url, endpoint: endpoint).utf8.elementsEqual((parent + "/" + entry.name).utf8)
            else { throw DAVFileError.malformed }
            byName[Data(entry.name.utf8)] = entry
        }
        guard plan.missingCreationEvidenceCount == 0 else { throw DAVFileError.stale }
        let confirmed = plan.siblings.filter { byName[Data($0.name.utf8)]?.isDirectory == true }
        let updates = try (plan.candidates + confirmed).map { folder -> [String] in
            guard folder.parent == plan.listing.id.rawValue,
                  var entry = byName[Data(folder.name.utf8)], entry.isDirectory,
                  let original = folder.created, entry.createdAt == original else { throw DAVFileError.stale }
            if let validator = plan.etags[folder.id], entry.etag != validator { throw DAVFileError.stale }
            entry.directoryGeneration = UUID()
            return [String(decoding: try encoder.encode(entry), as: UTF8.self), folder.id, parent + "/" + folder.name]
        }
        return try database { db in
            guard Date() < plan.validUntil, try stillCurrent(db, plan.listing) else { throw DAVFileError.stale }
            for params in updates {
                try Task.checkCancellation()
                _ = try rows(db, "UPDATE nodes SET entry=? WHERE id=? AND path=? AND entry=''", params)
                guard sqlite3_changes(db) == 1 else { throw DAVFileError.stale }
            }
            try Task.checkCancellation()
            return updates.count
        }
    }

    func beginListing(_ id: NSFileProviderItemIdentifier, at url: URL, endpoint: URL) throws -> DirectoryRead {
        let expected = try key(url, endpoint: endpoint)
        return try database(writing: false) { db in
            let current = try path(db, id: id)
            guard current.utf8.elementsEqual(expected.utf8), try activeParent(db, path: current) == id
            else { throw DAVFileError.stale }
            return DirectoryRead(id: id, path: current, revision: try revision(db))
        }
    }

    /// Before accepting the disappearance of a populated subtree, verify
    /// independently of its parent's listing. Ordinary listings do not issue
    /// additional network requests.
    func omittedPopulatedFolders(_ listing: DirectoryRead, returned: [DAVEntry], endpoint: URL) throws -> [URL] {
        let paths = try Set(returned.map { Data(try key($0.url, endpoint: endpoint).utf8) })
        let base = listing.path, prefix = base.isEmpty ? "" : base + "/"
        return try database(writing: false) { db in
            guard try stillCurrent(db, listing) else { throw DAVFileError.stale }
            let children = try rows(db, """
                SELECT path FROM nodes WHERE entry<>'' AND path>=? AND path<?
                AND instr(substr(path,length(?)+1),'/')=0
                """, [prefix, base.isEmpty ? "\u{10ffff}\u{10ffff}" : base + "0", prefix])
            var result = [URL]()
            for row in children where !paths.contains(Data(row[0].utf8)) {
                let p = row[0]
                if try !rows(db, "SELECT 1 FROM nodes WHERE path>=? AND path<? AND entry<>'' LIMIT 1", [p+"/",p+"0"]).isEmpty {
                    result.append(try remote(p, endpoint: endpoint))
                }
            }
            return result
        }
    }

    /// A single 404/410 for a visited folder is not proof that every
    /// descendant is gone. Re-list its parent first. A complete listing can
    /// tombstone entries while keeping their identifiers for reappearance.
    func confirmMissingFolder(_ listing: DirectoryRead) throws {
        guard !listing.path.isEmpty else { return }
        try database { db in
            guard try stillCurrent(db, listing) else { throw DAVFileError.stale }
            let parentPath = listing.path.split(separator: "/").dropLast().joined(separator: "/")
            let parent = try id(db, path: parentPath)
            _ = try rows(db, "INSERT OR REPLACE INTO visited(id,checked) VALUES(?,0)", [parent.rawValue])
        }
    }

    private func stillCurrent(_ db: OpaquePointer, _ listing: DirectoryRead) throws -> Bool {
        guard try path(db, id: listing.id).utf8.elementsEqual(listing.path.utf8) else { return false }
        let latest = try revision(db)
        guard latest != listing.revision else { return true }
        guard latest > listing.revision, latest - listing.revision <= 4096 else { return false }
        let events = try rows(db, "SELECT prior,path FROM working_events WHERE seq>?", [String(listing.revision)])
        guard events.count == latest - listing.revision else { return false }
        // Any intervening change in this subtree can make a listing destructive,
        // including an upload into a folder missing from the stale response.
        return !events.contains { paths in
            paths.contains { value in
                !value.isEmpty && (listing.path.isEmpty || value == listing.path ||
                    value.hasPrefix(listing.path + "/") || listing.path.hasPrefix(value + "/"))
            }
        }
    }

    struct WorkingRead {
        // nil means a complete comparison. An empty list is a verified unchanged poll.
        let changed: [String]?
        fileprivate let revision: Int64
        fileprivate let context: String
    }

    func beginWorkingRead(from anchor: NSFileProviderSyncAnchor, context: String, vault: String? = nil) throws -> WorkingRead {
        try database(writing: false) { db in
            let head = try revision(db)
            // An indexed recovery area has a server-owned visibility marker. Its
            // availability can change without any local mutation.
            if let vault, try !rows(db, "SELECT 1 FROM nodes WHERE entry<>'' AND (path=? OR (path>=? AND path<?)) LIMIT 1",
                                   [vault,vault+"/",vault+"0"]).isEmpty {
                return WorkingRead(changed: nil, revision: head, context: "")
            }
            let fallback = WorkingRead(changed: nil, revision: head, context: context)
            guard !context.isEmpty, anchor.rawValue.count == 64,
                  let row = try rows(db, "SELECT seq,anchor,context FROM working_base WHERE slot=1").first,
                  let seq = Int64(row[0]), seq >= 0, seq <= head, head - seq <= 4096,
                  Data(row[1].utf8) == anchor.rawValue, let stamp = snapshotStamp(anchor),
                  row[2] == context + "." + stamp
            else { return fallback }
            let events = try rows(db, "SELECT item FROM working_events WHERE seq>?", [row[0]])
            guard events.count == head - seq else { return fallback }
            let ids = Set(events.map { $0[0] })
            guard ids.count <= 512 else { return fallback }
            return WorkingRead(changed: ids.sorted(), revision: head, context: context)
        }
    }

    func finishWorkingRead(_ read: WorkingRead, anchor: NSFileProviderSyncAnchor) throws {
        guard !read.context.isEmpty, let stamp = snapshotStamp(anchor) else { return }
        try database { db in
            // A concurrent write is never acknowledged by an older computation.
            guard try revision(db) == read.revision else { return }
            _ = try rows(db, "INSERT OR REPLACE INTO working_base(slot,seq,anchor,context) VALUES(1,?,?,?)",
                         [String(read.revision), String(decoding: anchor.rawValue, as: UTF8.self), read.context + "." + stamp])
        }
    }

    typealias Node = (NSFileProviderItemIdentifier, NSFileProviderItemIdentifier, DAVEntry)

    /// Return current, not originally cached, paths after folder moves. An unseen
    /// directory can make previously orphaned descendants visible, so reconcile
    /// topology changes with the full snapshot rather than guessing membership.
    func changedNodes(_ read: WorkingRead, endpoint: URL, previous: [String:String]) throws -> [Node]? {
        guard let changed = read.changed else { return nil }
        return try database(writing: false) { db in
            guard try revision(db) == read.revision else { return nil }
            var result: [Node] = []
            let decoder = JSONDecoder()
            for id in changed {
                try Task.checkCancellation()
                guard let row = try rows(db, "SELECT path,entry FROM nodes WHERE id=? AND entry<>''", [id]).first else { continue }
                let path = row[0]
                let parts = path.split(separator: "/")
                guard let name = parts.last else { return nil }
                let parent = parts.dropLast().joined(separator: "/")
                let parentID: NSFileProviderItemIdentifier
                if parent.isEmpty { parentID = .rootContainer }
                else {
                    guard let value = try rows(db, "SELECT id FROM nodes WHERE path=? AND entry<>''", [parent]).first?.first else { return nil }
                    parentID = .init(value)
                }
                let stored = try decoder.decode(DAVEntry.self, from: Data(row[1].utf8))
                if stored.isDirectory, previous[id] == nil,
                   try !rows(db, "SELECT 1 FROM nodes WHERE path>=? AND path<? AND entry<>'' LIMIT 1", [path+"/",path+"0"]).isEmpty {
                    return nil
                }
                let entry = DAVEntry(url: try remote(path, endpoint: endpoint), name: String(name), isDirectory: stored.isDirectory,
                                     size: stored.size, createdAt: stored.createdAt, modifiedAt: stored.modifiedAt, etag: stored.etag,
                                     directoryGeneration: stored.directoryGeneration)
                result.append((.init(id), parentID, entry))
            }
            return result
        }
    }
}
