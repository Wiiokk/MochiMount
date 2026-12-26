import CryptoKit
import Foundation

/// Keep plans.json readable by earlier releases. The mirror describes the same
/// generation, so removing a plan also retires its local authorization.
struct BackupPlanStore {
    let directory: URL
    var primary: URL { directory.appendingPathComponent("plans.json") }
    var mirror: URL { directory.appendingPathComponent("plans.recovery") }
    static let review = tr("计划已暂停，请核对原件和备份位置后再运行或开启自动备份。")

    private struct Snapshot: Codable {
        let payload: Data
        let digest: Data

        init(_ payload: Data) {
            self.payload = payload
            digest = Data(SHA256.hash(data: payload))
        }

        var verified: Data? { Data(SHA256.hash(data: payload)) == digest ? payload : nil }
    }

    private func validate(_ rules: [BackupRule]) throws {
        guard Set(rules.map(\.id)).count == rules.count,
              rules.allSatisfy({ !$0.account.isEmpty && !$0.bookmark.isEmpty && (0...23).contains($0.hour)
                  && $0.target.allSatisfy(DropDestinations.validComponent) && !BrowserSafety.possibleVault($0.target) })
        else { throw DAVFileError.invalidPath }
    }

    private func decode(_ bytes: Data) throws -> [BackupRule] {
        let rules = try JSONDecoder().decode([BackupRule].self, from: bytes)
        try validate(rules)
        return rules
    }

    private func read(_ file: URL) throws -> Data? {
        // An unreadable file is not a missing file. Never repair over an I/O error.
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular else { throw DAVFileError.invalidPath }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
        return try Data(contentsOf: file)
    }

    func load() throws -> (rules: [BackupRule], notice: String) {
        let original = try read(primary)
        let copy = try read(mirror)
        guard original != nil || copy != nil else { return ([], "") }
        let verified = copy.flatMap { try? JSONDecoder().decode(Snapshot.self, from: $0) }?.verified
        var rules: [BackupRule]
        let notice: String
        if let original, let current = try? decode(original) {
            guard let verified else {
                // First launch after upgrading, or a damaged mirror.
                try write(JSONEncoder().encode(Snapshot(original)), to: mirror)
                return (current, "")
            }
            if original == verified { return (current, "") }
            // A crash can land between either rename. A rule missing from one
            // side may have been revoked. Never restore it from the other side.
            let mirrored = try decode(verified)
            let common = Dictionary(uniqueKeysWithValues: mirrored.map { ($0.id, $0) })
            rules = current.filter { plan in
                guard let other = common[plan.id] else { return false }
                return other.account == plan.account && other.target == plan.target
                    && other.bookmark == plan.bookmark && other.identity == plan.identity
            }
            notice = tr("两份记录不一致，已保留双方授权一致的 \(rules.count) 项计划并暂停自动备份。")
        } else {
            guard let verified else { throw DAVFileError.invalidPath }
            rules = try decode(verified)
            if let original {
                try write(original, to: primary.appendingPathExtension("damaged-" + UUID().uuidString))
            }
            notice = tr("已从本机副本恢复 \(rules.count) 项备份计划。")
        }
        for i in rules.indices {
            rules[i].enabled = false
            rules[i].failure = Self.review
        }
        try save(rules)
        return (rules, notice)
    }

    func save(_ rules: [BackupRule]) throws {
        try validate(rules)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let bytes = try JSONEncoder().encode(rules)
        // The primary is the commit point. Failure to save the mirror must
        // never silently publish a plan that the user believes wasn't saved.
        try write(JSONEncoder().encode(Snapshot(bytes)), to: mirror)
        try write(bytes, to: primary)
    }

    // The files contain security-scoped bookmarks. Set permissions before
    // publishing each file with a same-directory atomic rename.
    private func write(_ bytes: Data, to destination: URL) throws {
        let temp = directory.appendingPathComponent(".plans-" + UUID().uuidString)
        try bytes.write(to: temp, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: temp) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
        guard rename(temp.path, destination.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
