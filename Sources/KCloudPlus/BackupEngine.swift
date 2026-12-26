import CryptoKit
import Foundation

struct BackupReceipt: Codable, Identifiable, Sendable {
    var id = UUID()
    var finished = Date()
    var batch: String?
    var uploaded = 0
    var verified = 0
    var unchanged = 0
    var ignored = 0
    var directories = 0
    var bytes: Int64 = 0
    var issues = [String]()
    var complete: Bool { issues.isEmpty }
}

/// Append-only incremental archives. Each successful write is checked at its final URL
/// and checkpointed independently. Nothing in a previous cloud batch is moved or deleted.
enum BackupEngine {
    struct Checkpoint: Codable {
        let original: String
        let stamp: DropSourceStamp
        let destination: [String]
        let digest: UploadFingerprint?
        let verifiedAt: Date?
        let etag: String?
        let modifiedAt: Date?
    }
    enum Exclude {
        static func parsed(_ text: String) -> [String] {
            text.lowercased().split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "\n" })
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        static func matches(_ path: String, rules: [String]) -> Bool {
            let leaf = (path as NSString).lastPathComponent.lowercased()
            if UploadPreflight.temporary(leaf) || [".git", ".svn", ".trash", ".trashes", ".spotlight-v100"].contains(leaf) { return true }
            return rules.contains { rule in
                if rule.hasPrefix("*.") { return leaf.hasSuffix(String(rule.dropFirst())) }
                if rule.hasSuffix(".*") { return leaf.hasPrefix(String(rule.dropLast())) }
                return leaf == rule || path.lowercased() == rule
            }
        }
    }

    static func archiveName(_ source: String, id: UUID) -> String {
        var clean = String(source.prefix(45)).components(separatedBy:
            CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:*?\"<>|"))).joined(separator: "_")
        while clean.utf8.count > 170 { clean.removeLast() }
        return (clean.isEmpty ? tr("本机备份") : clean) + tr(" · ") + id.uuidString.prefix(8)
    }

    static func valid(source: URL, provider: URL) -> Bool {
        let src = source.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let dest = provider.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        return source.isFileURL && src.count > 1 && !src.starts(with: dest) && !dest.starts(with: src)
            && !src.contains("CloudStorage") && !src.contains("Mobile Documents")
            && !FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL.pathComponents.starts(with: src)
    }
    static func indexKey(_ path: String) -> String {
        SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined() + ".json"
    }
    static func run(source: URL, target: [String], archive: String, exclusions: [String], journal: URL,
                    credentials c: DAVAccessCredentials, sourceIdentity: BackupRule.SourceID? = nil,
                    authorize: @escaping @Sendable () async throws -> Void = {},
                    beforeCommit: @escaping @Sendable () async throws -> Void = {},
                    announce: @escaping @Sendable (Int, Int, String) async -> Void = { _,_,_ in },
                    committed: @escaping @Sendable (DAVEntry, UploadFingerprint) async throws -> Void = { _,_ in }) async throws -> BackupReceipt {
        func valid(_ path: [String]) -> Bool {
            path.allSatisfy { DropDestinations.validComponent($0) && UploadPreflight.nameError($0, endpoint: c.endpoint) == nil }
                && !BrowserSafety.possibleVault(path)
        }
        func remote(_ path: [String]) throws -> URL {
            guard valid(path) else { throw DAVFileError.invalidPath }
            return try path.reduce(c.endpoint) { try DAVFiles.safeChildURL(endpoint: c.endpoint, directory: $0, name: $1) }
        }
        func check() async throws {
            try Task.checkCancellation()
            try await authorize()
            try Task.checkCancellation()
        }
        let base = target + [archive]
        guard source.isFileURL, try DropSourceStamp(source).isDirectory, valid(base) else { throw DAVFileError.invalidPath }
        try await check()
        if let sourceIdentity, try sourceIdentity != BackupRule.SourceID(source) { throw DAVFileError.stale }
        var review = DropReviewItem(source: source, name: source.lastPathComponent)
        try UploadPreflight.snapshot(source, endpoint: c.endpoint, into: &review, excluding: { Exclude.matches($0, rules: exclusions) })
        if let sourceIdentity, try sourceIdentity != BackupRule.SourceID(source) { throw DAVFileError.stale }
        var report = BackupReceipt()
        report.ignored = review.ignoredCount
        if let first = review.issues.first {
            throw CloudFailure(tr("检查到 \(review.issues.count + review.additionalIssueCount) 项问题。请先处理或排除“\(first.file.lastPathComponent)” · \(first.reason)"))
        }
        let row = review
        let order = row.stamps.keys.filter { !$0.isEmpty }.sorted()
        let dirs = Set(order.map { ($0 as NSString).deletingLastPathComponent })
        let leaves = order.filter { !dirs.contains($0) }
        let manager = FileManager.default
        try manager.createDirectory(at: journal, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let timestamp = DateFormatter()
        timestamp.locale = Locale(identifier: "en_US_POSIX")
        timestamp.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let batch = timestamp.string(from: Date()) + " " + report.id.uuidString.prefix(8)
        let segment = base + [String(batch)]
        var created = Set<[String]>()
        if !target.isEmpty {
            let targetURL = try remote(target)
            guard try await DAVFiles.metadata(at: targetURL, credentials: c)?.isDirectory == true else {
                throw CloudFailure(tr("备份目标不存在或已经移动，请重新选择。"))
            }
        }
        func ensure(_ path: [String]) async throws {
            guard path.starts(with: base) else { throw DAVFileError.invalidPath }
            for depth in base.count...path.count {
                let current = Array(path.prefix(depth))
                if created.contains(current) { continue }
                try await check()
                let url = try remote(current)
                if let existing = try await DAVFiles.metadata(at: url, credentials: c) {
                    guard current == base && existing.isDirectory else { throw DAVFileError.exists }
                } else {
                    let parent = try remote(Array(current.dropLast()))
                    try await beforeCommit()
                    try await check()
                    try await DAVFiles.createFolder(endpoint: c.endpoint, username: c.username, password: c.password,
                                                    directory: parent, name: current.last!)
                    report.directories += 1
                }
                created.insert(current)
            }
        }
        func save(_ entry: Checkpoint, to file: URL) throws {
            try JSONEncoder().encode(entry).write(to: file, options: .atomic)
        }
        // A crash between the MOVE and final GET leaves a candidate alongside the last
        // successful index entry. Never replace that verified entry with an unverified one.
        files: for (i, path) in leaves.enumerated() {
            try await check()
            await announce(i + 1, leaves.count, tr("检查 · ") + path)
            let parts = path.split(separator: "/").map(String.init)
            guard let stamp = row.stamps[path], let leaf = parts.last else { throw DAVFileError.invalidPath }
            _ = try row.checkedURL(path)
            let index = journal.appendingPathComponent(indexKey(path))
            let candidate = index.appendingPathExtension("pending")
            for url in [candidate, index] where manager.fileExists(atPath: url.path) {
                let old = try JSONDecoder().decode(Checkpoint.self, from: Data(contentsOf: url))
                guard old.original == path, old.destination.starts(with: base), old.destination.count == segment.count + parts.count,
                      Array(old.destination.suffix(parts.count)) == parts else { throw DAVFileError.invalidPath }
                if old.stamp == stamp, let previous = try await DAVFiles.metadata(at: remote(old.destination), credentials: c),
                   previous.isDirectory == stamp.isDirectory {
                    if stamp.isDirectory { report.unchanged += 1; continue files }
                    if let proof = old.digest, previous.size == proof.bytes {
                        if url == index, old.verifiedAt != nil, let tag = previous.etag, tag.hasPrefix("\""), tag == old.etag, previous.modifiedAt == old.modifiedAt {
                            report.unchanged += 1
                            continue files
                        }
                        try await check()
                        await announce(i + 1, leaves.count, tr("回读核验 · ") + path)
                        if try await ManagedUpload.matches(previous, proof: proof, credentials: c) {
                            try save(.init(original: path, stamp: stamp, destination: old.destination, digest: proof,
                                           verifiedAt: Date(), etag: previous.etag, modifiedAt: previous.modifiedAt), to: index)
                            report.unchanged += 1
                            report.verified += 1
                            if url == candidate { try? manager.removeItem(at: candidate) }
                            if old.verifiedAt == nil { try await committed(previous, proof) }
                            continue files
                        }
                    }
                }
            }
            let destination = segment + parts
            let folder = stamp.isDirectory ? destination : Array(destination.dropLast())
            try await ensure(folder)
            report.batch = String(batch)
            _ = try row.checkedURL(path)
            if stamp.isDirectory {
                try save(.init(original: path, stamp: stamp, destination: destination, digest: nil, verifiedAt: nil,
                               etag: nil, modifiedAt: nil), to: index)
                continue
            }
            let frozen = try row.frozenCopy(path)
            let before: @Sendable () async throws -> Void = {
                try Task.checkCancellation()
                try await authorize()
                _ = try row.checkedURL(path)
            }
            await announce(i + 1, leaves.count, tr("上传 ") + WorkspaceFormat.bytes(stamp.bytes) + tr(" · ") + path)
            let result = try await ManagedUpload.sendRecorded(file: frozen.file, name: leaf, directory: remote(folder),
                credentials: c, beforeUpload: before, beforeCommit: {
                    try await beforeCommit()
                    try await before()
                }, checkpoint: { state in
                    if let proof = state.fingerprint {
                        let pending = Checkpoint(original: path, stamp: stamp, destination: destination, digest: proof,
                                                 verifiedAt: nil, etag: nil, modifiedAt: nil)
                        try JSONEncoder().encode(pending).write(to: candidate, options: .atomic)
                    }
                }, progress: { _,_ in })
            report.uploaded += 1
            try await check()
            await announce(i + 1, leaves.count, tr("回读核验 · ") + path)
            guard try await ManagedUpload.matches(result.entry, proof: result.proof, credentials: c) else {
                throw CloudFailure(tr("“\(leaf)”回读不一致。已保留旧备份及原件，请核对后重试。"))
            }
            try save(.init(original: path, stamp: stamp, destination: destination, digest: result.proof, verifiedAt: Date(),
                           etag: result.entry.etag, modifiedAt: result.entry.modifiedAt), to: index)
            try? manager.removeItem(at: candidate)
            report.verified += 1
            report.bytes += result.proof.bytes
            try await committed(result.entry, result.proof)
        }
        try Task.checkCancellation()
        for (path, stamp) in row.stamps {
            let file = path.isEmpty ? source : source.appendingPathComponent(path)
            guard try DropSourceStamp(file) == stamp else { throw CloudFailure(tr("备份期间源目录发生变化。已核验的文件仍保留，稍后可再次检查。")) }
        }
        report.finished = Date()
        return report
    }

    /// No bookmark, account ID, host name, absolute path or inode is included.
    static func export(_ journal: URL) throws -> Data {
        struct Proof: Encodable {
            let original: String
            let cloud: [String]
            let sha256: String?
            let verifiedAt: Date?
        }
        let rows = try FileManager.default.contentsOfDirectory(at: journal, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.map { url -> Proof in
                let old = try JSONDecoder().decode(Checkpoint.self, from: Data(contentsOf: url))
                return Proof(original: old.original, cloud: old.destination, sha256: old.digest?.hex, verifiedAt: old.verifiedAt)
            }.sorted { $0.original < $1.original }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(rows)
    }
}
