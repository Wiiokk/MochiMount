import CryptoKit
import Foundation
import SQLite3

/// App uploads can finish while Finder is disabled. Keep original fingerprints independently of transfer history.
struct AppUploadBaselines {
    var base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("MochiMount/UploadFingerprints", isDirectory: true)

    private func key(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func database<T>(account: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(base.appendingPathComponent(key(account) + ".sqlite").path, &handle,
                                     SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard let db = handle else { throw storageError }
        defer { sqlite3_close(db) }
        guard status == SQLITE_OK else { throw storageError }
        sqlite3_busy_timeout(db, 4000)
        let schema = "CREATE TABLE IF NOT EXISTS uploads(resource TEXT NOT NULL,instant REAL NOT NULL,value BLOB NOT NULL,PRIMARY KEY(resource,instant))"
        guard sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK else { throw storageError }
        return try body(db)
    }

    private var storageError: CloudFailure { CloudFailure(tr("无法访问本机的上传指纹记录。")) }
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    func save(_ proof: UploadFingerprint, remote: URL, account: String, at date: Date = Date()) throws {
        let encoded = try JSONEncoder().encode(UploadBaseline(fingerprint: proof, uploadedAt: date))
        try database(account: account) { db in
            var raw: OpaquePointer?
            guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO uploads VALUES(?,?,?)", -1, &raw, nil) == SQLITE_OK,
                  let stmt = raw else { throw storageError }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_bind_text(stmt, 1, key(remote.path), -1, transient) == SQLITE_OK,
                  sqlite3_bind_double(stmt, 2, date.timeIntervalSince1970) == SQLITE_OK,
                  encoded.withUnsafeBytes({ sqlite3_bind_blob(stmt, 3, $0.baseAddress, Int32($0.count), transient) }) == SQLITE_OK,
                  sqlite3_step(stmt) == SQLITE_DONE else { throw storageError }
        }
    }

    func latest(for target: FinderVerificationTarget, account: String) throws -> UploadBaseline? {
        try database(account: account) { db in
            func lookup(_ url: URL, after: Date?, before: Date?) throws -> UploadBaseline? {
                var raw: OpaquePointer?
                let sql = "SELECT value FROM uploads WHERE resource=? AND instant>=? AND instant<=? ORDER BY instant DESC LIMIT 1"
                guard sqlite3_prepare_v2(db, sql, -1, &raw, nil) == SQLITE_OK, let stmt = raw else { throw storageError }
                defer { sqlite3_finalize(stmt) }
                guard sqlite3_bind_text(stmt, 1, key(url.path), -1, transient) == SQLITE_OK,
                      sqlite3_bind_double(stmt, 2, (after ?? .distantPast).timeIntervalSince1970) == SQLITE_OK,
                      sqlite3_bind_double(stmt, 3, (before ?? .distantFuture).timeIntervalSince1970) == SQLITE_OK else { throw storageError }
                let status = sqlite3_step(stmt)
                if status == SQLITE_DONE { return nil }
                guard status == SQLITE_ROW, let bytes = sqlite3_column_blob(stmt, 0) else { throw storageError }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
                return try JSONDecoder().decode(UploadBaseline.self, from: data)
            }
            let current = try lookup(target.remote, after: target.lastMovedAt, before: nil)
            let previous = try target.previousPath.flatMap { try lookup($0, after: nil, before: target.firstMovedAt) }
            return [target.baseline, current, previous].compactMap { $0 }.max { $0.uploadedAt < $1.uploadedAt }
        }
    }
}
