import FileProvider
import Foundation
import CryptoKit
import SQLite3

/// Synthetic pre-1.1 index. No live domain, filesystem items, credentials or network.
@main enum DirectoryRepairChecks {
    static func main() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let endpoint = URL(string: "https://dav.invalid/allowed")!
        let fixture = "repair-fixture"
        let index = NativeProviderIndex(account: fixture, base: base)
        let date = Date(timeIntervalSince1970: 1_650_000_000.123456)
        func dir(_ root: URL, _ name: String) -> DAVEntry {
            .init(url: root.appendingPathComponent(name), name: name, isDirectory: true,
                  size: nil, createdAt: date, modifiedAt: date, etag: name == "00" ? "old" : nil)
        }
        let root = dir(endpoint, "缓存")
        let rootID = try index.remember([root], endpoint: endpoint)[0].0
        let entries = (0..<256).map { dir(root.url, String(format: "%02x", $0)) }
        let folders = try index.remember(entries, endpoint: endpoint, completeDirectory: root.url)
        let first = folders[0]
        let leaf = DAVEntry(url: first.2.url.appendingPathComponent("data.bin"), name: "data.bin",
                            isDirectory: false, size: 4096, createdAt: date, modifiedAt: date, etag: "v1")
        let sibling = folders[209]
        let extra = DAVEntry(url: sibling.2.url.appendingPathComponent("extra.bin"), name: "extra.bin",
                             isDirectory: false, size: 1234, createdAt: date, modifiedAt: date, etag: "v2")
        for f in folders.prefix(210) {
            let children = f.0 == first.0 ? [leaf] : f.0 == sibling.0 ? [extra] : []
            _ = try index.remember(children, endpoint: endpoint, completeDirectory: f.2.url)
        }
        let ticket = try index.beginListing(rootID, at: root.url, endpoint: endpoint)
        let missing = try index.omittedPopulatedFolders(ticket, returned: Array(entries.dropFirst(208)), endpoint: endpoint)
        precondition(missing == [first.2.url])
        let ids = Set(try index.known(endpoint: endpoint).map { $0.0.rawValue })
        let rows = folders.prefix(208).map { NativeProviderIndex.PendingFolder(
            id: $0.0.rawValue, parent: $0.1.rawValue, name: $0.2.name, created: date) }
        let healthy = try index.folderRepair(rows, endpoint: endpoint)
        precondition(healthy == nil)
        let name = SHA256.hash(data: Data(fixture.utf8)).map { String(format:"%02x",$0) }.joined()
        let file = base.appendingPathComponent("ProviderIndex/" + name + "/index.sqlite")
        @discardableResult
        func fixtureSQL(_ sql: String) -> Int32 {
            var db: OpaquePointer?
            guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { fatalError() }
            defer { sqlite3_close(db) }
            precondition(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
            return sqlite3_changes(db)
        }
        let undatedRows = rows.map { NativeProviderIndex.PendingFolder(id: $0.id, parent: $0.parent,
                                                                      name: $0.name, created: nil) }
        // A legacy tombstone must never be backfilled from the remote name
        // alone. Opening the old database should not rewrite other rows.
        fixtureSQL("""
            DROP TRIGGER capture_directory_proof;
            DROP TRIGGER invalidate_directory_proof;
            DROP TRIGGER discard_directory_proof;
            DROP TABLE directory_proofs;
            UPDATE nodes SET entry='' WHERE path='缓存/00';
            """)
        let upgraded = NativeProviderIndex(account: fixture, base: base)
        let legacy = try upgraded.folderRepair(undatedRows, endpoint: endpoint)!
        precondition(legacy.missingCreationEvidenceCount == 1)
        do {
            try upgraded.restoreFolders(legacy, listed: entries, endpoint: endpoint)
            fatalError("legacy tombstone restored by name alone")
        } catch DAVFileError.stale {}
        let withTime = try upgraded.folderRepair(rows, endpoint: endpoint)!
        let repaired = try upgraded.restoreFolders(withTime, listed: entries, endpoint: endpoint)
        precondition(repaired == 1)
        fixtureSQL("BEGIN; UPDATE nodes SET entry='' WHERE path='缓存/00'; ROLLBACK")
        precondition(fixtureSQL("DELETE FROM directory_proofs") == 0)
        let count = fixtureSQL("UPDATE nodes SET entry='' WHERE path>='缓存/00' AND path<='缓存/d1' AND length(path)=5")
        precondition(count == 210)
        do {
            _ = try index.remember([leaf], endpoint: endpoint)
            fatalError("orphan refreshed")
        } catch DAVFileError.stale {}
        do {
            _ = try index.beginListing(first.0, at: first.2.url, endpoint: endpoint)
            fatalError("tombstone enumerated")
        } catch DAVFileError.stale {}
        let duplicate = try index.folderRepair(rows + [rows[0]], endpoint: endpoint)
        precondition(duplicate == nil)
        guard let plan = try index.folderRepair(rows, endpoint: endpoint) else { fatalError() }
        precondition(plan.candidates.count == 208 && plan.siblings.map(\.id) == [sibling.0.rawValue])
        for invalid in [Array(entries.dropFirst()), entries + [entries[0]], entries + [dir(root.url, "AF")]] {
            do {
                try index.restoreFolders(plan, listed: invalid, endpoint: endpoint)
                fatalError("unreliable listing accepted")
            } catch DAVFileError.stale {} catch DAVFileError.malformed {}
        }
        let bad = NativeProviderIndex.PendingFolder(id: rows[0].id, parent: rows[0].parent,
            name: rows[0].name, created: date.addingTimeInterval(600))
        let different = try index.folderRepair([bad], endpoint: endpoint)!
        do {
            try index.restoreFolders(different, listed: entries, endpoint: endpoint)
            fatalError("different directory accepted")
        } catch DAVFileError.stale {}
        let restarted = NativeProviderIndex(account: fixture, base: base)
        let recovered = try restarted.folderRepair(undatedRows, endpoint: endpoint)!
        precondition(recovered.missingCreationEvidenceCount == 0 && recovered.candidates == rows)
        precondition(recovered.siblings.first?.created == date)
        let replaced = DAVEntry(url: first.2.url, name: first.2.name, isDirectory: true, size: nil,
                                createdAt: date.addingTimeInterval(0.25), modifiedAt: date, etag: first.2.etag)
        let changed = DAVEntry(url: first.2.url, name: first.2.name, isDirectory: true, size: nil,
                               createdAt: date, modifiedAt: date, etag: "new")
        for mismatch in [replaced, changed] {
            do {
                try index.restoreFolders(recovered, listed: [mismatch] + Array(entries.dropFirst()), endpoint: endpoint)
                fatalError("same-name replacement accepted")
            } catch DAVFileError.stale {}
        }
        let other = try restarted.folderRepair(undatedRows, endpoint: URL(string: "https://other.invalid/allowed")!)!
        precondition(other.missingCreationEvidenceCount == 209)
        fixtureSQL("UPDATE directory_proofs SET recorded=0 WHERE id='\(first.0.rawValue)'")
        let expired = try restarted.folderRepair(undatedRows, endpoint: endpoint)!
        precondition(expired.missingCreationEvidenceCount == 1)
        fixtureSQL("UPDATE directory_proofs SET recorded=unixepoch(),parent='different' WHERE id='\(first.0.rawValue)'")
        let wrongParent = try restarted.folderRepair(undatedRows, endpoint: endpoint)!
        precondition(wrongParent.missingCreationEvidenceCount == 1)
        fixtureSQL("UPDATE directory_proofs SET parent='\(rootID.rawValue)' WHERE id='\(first.0.rawValue)'")
        let undated = DAVEntry(url: first.2.url, name: first.2.name, isDirectory: true, size: nil,
                               createdAt: nil, modifiedAt: date, etag: nil)
        do {
            try index.restoreFolders(plan, listed: [undated] + Array(entries.dropFirst()), endpoint: endpoint)
            fatalError("directory without remote creation proof accepted")
        } catch DAVFileError.stale {}
        let remains = try index.cachedEntry(for: first.0)
        precondition(remains == nil)
        _ = try index.remember([dir(root.url, "new")], endpoint: endpoint)
        do {
            try index.restoreFolders(plan, listed: entries, endpoint: endpoint)
            fatalError("concurrent change missed")
        } catch DAVFileError.stale {}
        let next = try index.folderRepair(undatedRows, endpoint: endpoint)!
        let n = try index.restoreFolders(next, listed: entries, endpoint: endpoint)
        precondition(fixtureSQL("DELETE FROM directory_proofs") == 1) // One untouched, empty sibling.
        let after = try index.known(endpoint: endpoint)
        let absent = try index.cachedEntry(for: folders[208].0)
        let again = try index.folderRepair(rows, endpoint: endpoint)
        precondition(n == 209 && absent == nil && again == nil)
        precondition(after.contains { $0.1 == sibling.0 && $0.2 == extra })
        precondition(ids.subtracting(after.map { $0.0.rawValue }) == [folders[208].0.rawValue])
        precondition(after.contains { $0.1 == first.0 && $0.2 == leaf })
        precondition(after.contains { $0.2.name == "new" })
        let conflict = DAVEntry(url: first.2.url, name: first.2.name, isDirectory: false,
                                size: 1, createdAt: date, modifiedAt: date, etag: "conflict")
        do {
            _ = try index.remember([conflict], endpoint: endpoint)
            fatalError("replaced nonempty folder with a file")
        } catch DAVFileError.stale {}
        let fresh = try index.beginListing(rootID, at: root.url, endpoint: endpoint)
        let partial = try index.remember([], endpoint: endpoint, completeDirectory: root.url,
                                         expecting: fresh, confirmedRemovals: [sibling.2.url])
        precondition(partial.count == 1 && partial.first?.0 == first.0)
        let remaining = try index.known(endpoint: endpoint)
        precondition(remaining.contains { $0.1 == first.0 && $0.2 == leaf })
        precondition(!remaining.contains { $0.0 == sibling.0 || $0.1 == sibling.0 })
        print("208 undated pending folders restored by ID with prior evidence. Legacy, expired, changed and unrelated items protected.")
    }
}
