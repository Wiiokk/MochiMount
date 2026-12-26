import Foundation

/// Receipts are deliberately limited to live Finder creates. An index entry,
/// a matching name or an old transfer is never authority to discard a tree.
struct FolderImportProof: Sendable {
    struct Member: Sendable {
        let entry: DAVEntry
        let proof: UploadFingerprint?
    }
    let members: [String: Member]

    func verify(_ root: DAVEntry, parked: Bool,
                list: (DAVEntry) async throws -> [DAVEntry],
                hash: (DAVEntry) async throws -> Data) async throws {
        var seen = Set<String>()
        var pending = [("", root)]
        while let (path, entry) = pending.popLast() {
            try Task.checkCancellation()
            guard seen.insert(path).inserted, let record = members[path],
                  entry.isDirectory == record.entry.isDirectory else { throw ProviderWriteError.versionChanged }
            if !parked {
                guard entry.url.path.utf8.elementsEqual(record.entry.url.path.utf8) else { throw ProviderWriteError.versionChanged }
                if entry.isDirectory {
                    if let date = record.entry.createdAt {
                        guard date == entry.createdAt else { throw ProviderWriteError.versionChanged }
                    } else {
                        guard let tag = record.entry.etag, DAVFiles.isStrongETag(tag), tag == entry.etag else {
                            throw ProviderWriteError.missingValidation
                        }
                    }
                } else if !ProviderDAVWrites.sameVersion(record.entry, entry) { throw ProviderWriteError.versionChanged }
            }
            if entry.isDirectory {
                for child in try await list(entry) {
                    guard !child.name.isEmpty, !child.name.contains("/"), ![".", ".."].contains(child.name) else {
                        throw ProviderWriteError.incompleteDirectory
                    }
                    pending.append((path.isEmpty ? child.name : path + "/" + child.name, child))
                }
            } else {
                guard let proof = record.proof, proof.bytes == entry.size else { throw ProviderWriteError.missingValidation }
                if parked, try await hash(entry) != proof.sha256 { throw ProviderWriteError.contentMismatch }
            }
        }
        guard seen.count == members.count else { throw ProviderWriteError.incompleteDirectory }
    }

    func verify(_ root: DAVEntry, parked: Bool, login: DAVAccessCredentials) async throws {
        try await verify(root, parked: parked, list: { try await ProviderDAVWrites.childrenForMutation($0, login) },
                         hash: { try await ProviderDAVWrites.fingerprint($0, login) })
    }
}

final class FolderImports: @unchecked Sendable {
    static let shared = FolderImports()
    struct Path: Hashable {
        let account: String
        let parts: [String]
        func contains(_ child: Path) -> Bool {
            account == child.account && child.parts.starts(with: parts)
        }
        func relative(_ child: Path) -> String { child.parts.dropFirst(parts.count).joined(separator: "/") }
    }
    private struct Receipt {
        let member: FolderImportProof.Member
        let time: TimeInterval
    }
    private let lock = NSLock()
    private var active: [ObjectIdentifier: (Path, ProviderUploadOrigin)] = [:]
    private var receipts: [Path: Receipt] = [:]
    private var withdrawals: [Path: TimeInterval] = [:]
    private var closing = Set<Path>()
    private var lastSweep: TimeInterval = 0
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func begin(_ path: Path, origin: ProviderUploadOrigin) throws {
        try lock.withLock {
            guard !closing.contains(where: { $0.contains(path) }) else { throw CancellationError() }
            if now - lastSweep > 120 {
                lastSweep = now
                withdrawals = withdrawals.filter { now - $0.value < 120 }
                receipts = receipts.filter { now - $0.value.time < 24 * 3600 }
            }
            active[ObjectIdentifier(origin)] = (path, origin)
        }
    }

    func created(_ path: Path, entry: DAVEntry, proof: UploadFingerprint?) {
        lock.withLock {
            if entry.isDirectory {
                // A new MKCOL at a previously used path starts a distinct generation.
                receipts = receipts.filter { !path.contains($0.key) }
                withdrawals = withdrawals.filter { !path.contains($0.key) }
            }
            receipts[path] = Receipt(member: .init(entry: entry, proof: proof), time: now)
        }
    }

    func finish(_ origin: ProviderUploadOrigin) {
        let departed = origin.departed
        lock.withLock {
            if let (path, _) = active.removeValue(forKey: ObjectIdentifier(origin)), departed {
                withdrawals[path] = now
            }
        }
    }

    /// Freeze admission before draining children. A MOVE already in progress
    /// must report its committed fingerprint before we inspect the tree.
    func interrupt(_ folder: Path) async throws -> FolderImportProof? {
        let running: [ProviderUploadOrigin]? = try lock.withLock {
            guard !folder.parts.isEmpty, !closing.contains(where: { $0.contains(folder) || folder.contains($0) }) else {
                throw ProviderWriteError.versionChanged
            }
            let writes = active.values.filter { folder.contains($0.0) }.map { $0.1 }
            guard !writes.isEmpty || withdrawals.contains(where: { folder.contains($0.key) && now - $0.value < 120 }) else { return nil }
            closing.insert(folder)
            return writes
        }
        guard let running else { return nil }
        running.forEach { $0.cancel() }
        for origin in running { _ = await origin.completion() }
        return lock.withLock {
            let root = receipts[folder]
            var result: [String: FolderImportProof.Member] = [:]
            if let root, root.member.entry.isDirectory, now - root.time < 24 * 3600 {
                for (path, receipt) in receipts where folder.contains(path) && receipt.time >= root.time {
                    result[folder.relative(path)] = receipt.member
                }
            }
            return FolderImportProof(members: result)
        }
    }

    func end(_ folder: Path, removed: Bool) {
        lock.withLock {
            closing.remove(folder)
            if removed {
                receipts = receipts.filter { !folder.contains($0.key) }
                withdrawals = withdrawals.filter { !folder.contains($0.key) }
            } else {
                withdrawals[folder] = now
            }
        }
    }
}
