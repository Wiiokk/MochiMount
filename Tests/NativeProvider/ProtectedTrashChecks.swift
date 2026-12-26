import CryptoKit
import Foundation

extension DAVWriteChecks {
    /// For explicit online acceptance only. DAVWriteChecks wraps this in a fresh, owned test collection.
    static func smokeTrash(_ c: DAVAccessCredentials, _ work: URL) async throws {
        let store = ProtectedTrash(c, base: work)
        try await DAVFiles.createFolder(endpoint: c.endpoint, username: c.username, password: c.password, directory: c.endpoint, name: "Protected")
        let folder = try await ProviderDAVWrites.require(c.endpoint.appendingPathComponent("Protected"), c)
        try await store.protect(folder, item: "smoke-folder")
        let bytes = Data(("ProtectedTrash-" + UUID().uuidString).utf8)
        let input = work.appendingPathComponent("fixture")
        try bytes.write(to: input)
        _ = try await ManagedUpload.send(file: input, name: "保留样本.txt", directory: folder.url, credentials: c) { _, _ in }
        let source = try await ProviderDAVWrites.require(folder.url.appendingPathComponent("保留样本.txt"), c)
        try await store.routeDelete(source, key: "smoke-file", recursive: false, lookup: { _ in nil }) {
            throw Check.mismatch("protected route")
        }
        guard let archived = try await store.snapshot().latest else { throw Check.mismatch("archive receipt") }
        try expect(try await DAVFiles.metadata(at: source.url, credentials: c) == nil, "original gone")
        print("Protected file moved and original gone")
        let restarted = ProtectedTrash(c, base: work)
        _ = try await restarted.restore(archived.id)
        let restored = try await ProviderDAVWrites.require(source.url, c)
        try expect(try await ProviderDAVWrites.fingerprint(restored, c) == Data(SHA256.hash(data: bytes)), "file hash")
        print("Protected file restored and SHA-256 matched")
        let current = try await ProviderDAVWrites.require(folder.url, c)
        try await store.routeDelete(current, key: "smoke-folder", recursive: true, lookup: { _ in nil }) {
            throw Check.mismatch("protected folder route")
        }
        guard let archivedFolder = try await restarted.snapshot().latest else { throw Check.mismatch("folder archive receipt") }
        print("Protected folder moved and journal read")
        _ = try await restarted.restore(archivedFolder.id)
        let nested = try await ProviderDAVWrites.require(source.url, c)
        try expect(try await ProviderDAVWrites.fingerprint(nested, c) == Data(SHA256.hash(data: bytes)), "restored folder hash")
        try expect(try await restarted.snapshot().items.isEmpty, "empty history")
        print("Protected folder restored and nested SHA-256 matched")
        try await checkHistory(c, work, online: true)
    }

    static func checkTrash(_ c: DAVAccessCredentials, _ work: URL) async throws {
        let store = ProtectedTrash(c, base: work)
        func folder(_ name: String, in parent: URL) async throws -> DAVEntry {
            try await DAVFiles.createFolder(endpoint: c.endpoint, username: c.username, password: c.password, directory: parent, name: name)
            return try await ProviderDAVWrites.require(parent.appendingPathComponent(name), c)
        }
        func upload(_ contents: String, name: String, parent: URL) async throws -> DAVEntry {
            let temp = work.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temp) }
            try Data(contents.utf8).write(to: temp)
            _ = try await ManagedUpload.send(file: temp, name: name, directory: parent, credentials: c) { _, _ in }
            return try await ProviderDAVWrites.require(parent.appendingPathComponent(name), c)
        }
        func remove(_ e: DAVEntry, _ id: String, recursive: Bool = false) async throws {
            try await store.routeDelete(e, key: id, recursive: recursive, lookup: { _ in nil }) {
                throw Check.mismatch("unprotected delete invoked")
            }
        }
        let protected = try await folder("课程项目", in: c.endpoint)
        let nested = try await folder("报告", in: protected.url)
        let file = try await upload("retained bytes", name: "预算 #1.txt", parent: nested.url)
        var routedOrdinary = false
        try await store.routeDelete(file, key: "item", recursive: false, lookup: { _ in nil }) { routedOrdinary = true }
        try expect(routedOrdinary, "default opt out")
        try await store.protect(protected, item: "folder-id")
        let initialRule = try await store.snapshot(rulesOnly: true).folders.first!
        try expect(initialRule.enhancedVerification != true, "hashing defaults off")
        try await store.setVerification(initialRule.id, enabled: true)
        try await store.protect(protected, item: "folder-id")
        let checking = ProtectedTrash(c, base: work)
        try expect(try await checking.needsVerification(at: file.url, lookup: { _ in nil }),
                   "important folder inherited and preserved on repeat protect and restart")
        let external = c.endpoint.appendingPathComponent("课程项目2/另一个文件")
        try expect(try await !checking.needsVerification(at: external, lookup: { _ in nil }), "sibling excluded")
        try expect(try await checking.needsVerification(at: external, from: file.url, lookup: { _ in nil }),
                   "moving from protected folder still verifies")
        try await checking.setVerification(initialRule.id, enabled: false)
        try expect(try await !checking.needsVerification(at: file.url, lookup: { _ in nil }), "verification disabled")
        let rules = try await checking.snapshot(rulesOnly: true)
        try expect(rules.protects(["课程项目", "报告", "test.txt"], directory: false), "delete protection still active")
        print("Folder SHA-256 policy isolation, opt-in, nested lookup, persistence and opt-out verified")
        let foreign = DAVAccessCredentials(endpoint: c.endpoint, username: c.username, password: c.password, connectionID: "another-domain")
        try expect(try await ProtectedTrash(foreign, base: work).snapshot().folders.isEmpty, "domain isolation")
        let sibling = try await folder("课程项目2", in: c.endpoint)
        routedOrdinary = false
        try await store.routeDelete(sibling, key: "sibling", recursive: true, lookup: { _ in nil }) { routedOrdinary = true }
        try expect(routedOrdinary, "path component boundary")
        do { try await remove(nested, "dir", recursive: false); throw Check.mismatch("non-empty deletion") }
        catch ProviderWriteError.directoryNotEmpty {}
        try expect(try await store.snapshot().items.isEmpty, "rejected delete leaves no receipt")
        try await remove(file, "first")
        try expect(try await DAVFiles.metadata(at: file.url, credentials: c) == nil, "source removed")
        let restarted = ProtectedTrash(c, base: work)
        guard let receipt = try await restarted.snapshot().latest else { throw Check.mismatch("durable receipt") }
        try expect(receipt.path == ["课程项目", "报告", "预算 #1.txt"], "original relative path")

        // Recover a MOVE which committed before the extension persisted its reply.
        let contents = FileManager.default.enumerator(at: work, includingPropertiesForKeys: nil)!.allObjects as! [URL]
        let journal = try contents.first { file in
            guard file.lastPathComponent == "journal.json" else { return false }
            let json = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
            return (json["receipts"] as? [[String: Any]])?.isEmpty == false
        }!
        func phase(_ value: String) throws {
            var json = try JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as! [String: Any]
            var rows = json["receipts"] as! [[String: Any]]
            rows[0]["phase"] = value
            json["receipts"] = rows
            try JSONSerialization.data(withJSONObject: json).write(to: journal, options: .atomic)
        }
        try phase("moving")
        try expect(try await restarted.snapshot().latest?.id == receipt.id, "interrupted move reconciled")
        let collision = try await upload("other bytes", name: file.name, parent: nested.url)
        try await remove(collision, "first")
        do { _ = try await store.restore(receipt.id); throw Check.mismatch("restore overwrote original") }
        catch ProtectedTrash.Failure.occupied {}
        try expect(try await ProviderDAVWrites.fingerprint(collision, c) == Data(SHA256.hash(data: Data("other bytes".utf8))), "collision preserved")
        try await DAVFiles.delete(endpoint: c.endpoint, username: c.username, password: c.password, entry: collision)
        let denied = ProtectedTrash(c, base: work, authorize: { throw ProviderWriteError.readOnly })
        do { _ = try await denied.restore(receipt.id); throw Check.mismatch("revoked restore permitted") }
        catch ProviderWriteError.readOnly {}
        try expect(try await DAVFiles.metadata(at: file.url, credentials: c) == nil, "read-only preserved archive")
        let restoreAttempts = try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    do { return try await restarted.restore(receipt.id) == receipt.path }
                    catch ProtectedTrash.Failure.noEntry { return false }
                }
            }
            var count = 0
            for try await success in group { if success { count += 1 } }
            return count
        }
        try expect(restoreAttempts == 1, "concurrent restore exactly once")
        let source = try await ProviderDAVWrites.require(file.url, c)
        try expect(try await ProviderDAVWrites.fingerprint(source, c) == Data(SHA256.hash(data: Data("retained bytes".utf8))), "original bytes")
        try expect(try await restarted.snapshot().items.isEmpty, "restored receipt removed")
        try await remove(try await ProviderDAVWrites.require(protected.url, c), "collection", recursive: true)
        let record = try await store.snapshot().latest!
        try expect(record.directory, "folder archived")
        _ = try await store.restore(record.id)
        try expect(try await ProviderDAVWrites.require(file.url, c).size == 14, "nested folder restored")
        try await remove(try await ProviderDAVWrites.require(file.url, c), "fresh")
        let expired = try await store.snapshot().latest!
        let pastExpiry = expired.expires.addingTimeInterval(1)
        do { _ = try await store.restore(expired.id, at: pastExpiry); throw Check.mismatch("expired restore") }
        catch ProtectedTrash.Failure.expired {}
        let lookalike = try await folder("MochiMount-回收区-" + UUID().uuidString, in: c.endpoint)
        let rootEntries = try await DAVFiles.list(endpoint: c.endpoint, username: c.username, password: c.password, directory: c.endpoint)
        let visible = try await store.visible(rootEntries, url: { $0.url })
        try expect(visible.contains(where: { $0.name == lookalike.name }), "lookalike user folder stays visible")
        let vault = rootEntries.first { !visible.contains($0) }!
        let rulesOnly = try await store.snapshot(rulesOnly: true)
        try expect(rulesOnly.items.isEmpty && rulesOnly.reservedDirectory == vault.name, "reserved vault propagated to app")
        do { try await remove(vault, "vault", recursive: true); throw Check.mismatch("vault mutable from Finder") }
        catch ProtectedTrash.Failure.reserved {}
        let foreignFile = try await upload("keep", name: "foreign", parent: vault.url)
        try await store.prune(at: pastExpiry, maxItems: 0)
        try expect(try await store.snapshot().items.count == 1, "bounded expiry")
        try await denied.prune(at: pastExpiry)
        try expect(try await store.snapshot(at: pastExpiry).items.first?.detail?.contains("上次清理") == true, "failed cleanup visible")
        try await store.prune(at: pastExpiry)
        try expect(try await store.snapshot().items.isEmpty, "expired receipt cleaned")
        try expect(try await ProviderDAVWrites.require(foreignFile.url, c).size == 4, "foreign recovery objects preserved")
        let changed = try await upload("version A", name: "change.txt", parent: nested.url)
        try await remove(changed, "changed-key")
        let changedReceipt = try await store.snapshot().latest!
        let inVault = try await DAVFiles.list(endpoint: c.endpoint, username: c.username, password: c.password, directory: vault.url)
        let archived = inVault.first { $0.name.hasPrefix(changedReceipt.id.uuidString.lowercased()) }!
        try await DAVFiles.delete(endpoint: c.endpoint, username: c.username, password: c.password, entry: archived)
        let edited = try await upload("version B", name: archived.name, parent: vault.url)
        try await store.prune(at: changedReceipt.expires.addingTimeInterval(1))
        try expect(try await ProviderDAVWrites.fingerprint(edited, c) == Data(SHA256.hash(data: Data("version B".utf8))), "changed expiry retained")
        let marker = inVault.first { $0.name.hasPrefix("MochiMount-owner-") }!
        try await DAVFiles.delete(endpoint: c.endpoint, username: c.username, password: c.password, entry: marker)
        try expect(try await store.visible([vault], url: { $0.url }).count == 1, "unmarked collection visible")
        let untouched = try await upload("preserve", name: "untouched.txt", parent: nested.url)
        do { try await remove(untouched, "displaced"); throw Check.mismatch("unmarked vault accepted") }
        catch ProtectedTrash.Failure.displaced {}
        try expect(try await ProviderDAVWrites.require(untouched.url, c).size == 8, "displaced vault prevented deletion")
        try await store.trackFolderMove(from: protected.url, item: "restored-folder-id", lookup: { _ in nil })
        let movedPath = c.endpoint.appendingPathComponent("新位置")
        let rule = try await store.snapshot(lookup: { $0 == "restored-folder-id" ? movedPath : nil }).folders.first!
        try expect(rule.path == ["新位置"], "restored folder's new identity follows a subsequent rename")
        try await store.unprotect(rule.id)
        try expect(try await store.snapshot().folders.isEmpty, "protection disabled")
        print("Protected delete, crash recovery, collision-safe restore, folder history and scoped expiry verified")
        try await checkHistory(c, work, online: false)
    }
}

extension DAVWriteChecks {
    static func checkHistory(_ c: DAVAccessCredentials, _ work: URL, online: Bool) async throws {
        let store = ProtectedTrash(c, base: work.appendingPathComponent("history"))
        try await DAVFiles.createFolder(endpoint: c.endpoint, username: c.username, password: c.password,
                                        directory: c.endpoint, name: "Versions")
        let folder = try await ProviderDAVWrites.require(c.endpoint.appendingPathComponent("Versions"), c)
        try await store.protect(folder, item: "versions")
        guard let rule = try await store.snapshot(rulesOnly: true).folders.first else { throw Check.mismatch("missing rule") }
        try expect(rule.history == nil, "version history defaults off")
        try await store.setHistory(rule.id, policy: FinderVersionPolicy())
        let input = work.appendingPathComponent("version-input")
        let old = Data(("original-" + UUID().uuidString).utf8)
        var new = old
        new[0] ^= 1
        try old.write(to: input)
        _ = try await ManagedUpload.send(file: input, name: "版本样本.txt", directory: folder.url, credentials: c) { _, _ in }
        let file = try await ProviderDAVWrites.require(folder.url.appendingPathComponent("版本样本.txt"), c)
        func replace(_ source: DAVEntry, with data: Data, at instant: Date = Date()) async throws -> DAVEntry {
            try data.write(to: input)
            return try await ProviderDAVWrites.replace(source, to: source.url, contents: input, c, verifyContents: true,
                archivePrevious: { parked, hash in
                    try await store.archiveVersion(original: source.url, parked: parked.url, proof: hash, at: instant)
                }, warning: { _ in }, progress: { _, _ in })
        }
        let current = try await replace(file, with: new)
        let snapshot = try await store.snapshot()
        guard snapshot.latest == nil, let version = snapshot.items.first, version.isVersion == true else {
            throw Check.mismatch("missing version or version confused with last deletion")
        }
        let package = try await store.exportJournal()
        let migrated = ProtectedTrash(c, base: work.appendingPathComponent("reimport"))
        try await migrated.importJournal(package)
        try expect(try await migrated.snapshot().items.first?.id == version.id, "migration identity")
        try expect(try await migrated.snapshot().folders.first?.history == FinderVersionPolicy(), "migration settings")
        try expect(try await migrated.snapshot().items.first?.managedElsewhere == true, "recovery import has no expiry rights")
        if !online {
            try await store.lockVersion(version.id, locked: true)
            try await store.prune(at: version.expires.addingTimeInterval(1))
            try await migrated.prune(at: version.expires.addingTimeInterval(1))
            let pinned = try await store.snapshot(at: version.expires.addingTimeInterval(1)).items.first
            try expect(pinned?.ready == true && pinned?.lockedVersion == true, "locked history survives both cleanup tasks")
            _ = try await store.preview(version.id, at: version.expires.addingTimeInterval(1))
            do {
                try await migrated.lockVersion(version.id, locked: true)
                throw Check.mismatch("imported version locked by second Mac")
            } catch ProtectedTrash.Failure.foreign {}
            try await store.lockVersion(version.id, locked: false)
        }
        let restored = try await store.restore(version.id)
        guard restored.last != file.name, let leaf = restored.last else { throw Check.mismatch("unsafe original name") }
        let copy = try await ProviderDAVWrites.require(folder.url.appendingPathComponent(leaf), c)
        try expect(try await ProviderDAVWrites.fingerprint(copy, c) == Data(SHA256.hash(data: old)), "version digest")
        try expect(try await ProviderDAVWrites.fingerprint(current, c) == Data(SHA256.hash(data: new)), "current digest")
        print("Same-size replacement, version journal migration, restore as copy and both SHA-256 fingerprints verified")
        try await store.routeDelete(copy, key: "version-copy", recursive: false, lookup: { _ in nil }) {
            throw Check.mismatch("protected version copy")
        }
        guard let deleted = try await store.snapshot().latest else { throw Check.mismatch("missing delete receipt") }
        try await store.extend(deleted.id)
        let extended = try await store.snapshot().latest
        try expect((extended?.expires ?? .distantPast) > deleted.expires, "record extension")
        if !online {
            for _ in 0..<11 { try await store.extend(deleted.id) }
            do {
                try await store.extend(deleted.id, at: deleted.deleted.addingTimeInterval(11 * 86400))
                throw Check.mismatch("rolling expiry exceeded import limit")
            } catch ProtectedTrash.Failure.expired {}
            let backup = try await store.exportJournal()
            try await migrated.importJournal(backup)
            do {
                try await migrated.extend(deleted.id)
                throw Check.mismatch("second Mac changed cleanup deadline")
            } catch ProtectedTrash.Failure.foreign {}
        }
        try await store.prune(at: deleted.expires.addingTimeInterval(1))
        let alternate = try await store.restore(deleted.id, parent: [], rename: true)
        try expect(alternate == [leaf], "different parent")
        let moved = try await ProviderDAVWrites.require(c.endpoint.appendingPathComponent(leaf), c)
        try expect(try await ProviderDAVWrites.fingerprint(moved, c) == Data(SHA256.hash(data: old)), "alternate restore")
        print("Seven-day extension and alternate-folder recovery verified")
        if online { return }
        let foreign = DAVAccessCredentials(endpoint: c.endpoint, username: "different-user", password: "unused", connectionID: "test")
        do {
            try await ProtectedTrash(foreign, base: work).importJournal(package)
            throw Check.mismatch("wrong-account import")
        } catch ProtectedTrash.Failure.invalidBackup {}
        let other = try await replace(current, with: old)
        var last = try await replace(other, with: new)
        try expect(try await store.snapshot().items.count == 1, "autosave coalescing")
        for i in 1...4 {
            last = try await replace(last, with: Data("commit \(i)".utf8), at: Date().addingTimeInterval(Double(301 * i)))
        }
        try expect(try await store.snapshot(at: Date().addingTimeInterval(1300)).items.filter(\.ready).count == 3, "history count limit")
        try await store.prune(at: Date().addingTimeInterval(1300))
        try expect(try await store.snapshot().items.count == 3, "only expired versions cleaned")
        try await store.routeDelete(last, key: "renamed", recursive: false, lookup: { _ in nil }) { throw Check.mismatch("reroute") }
        _ = try await ManagedUpload.send(file: input, name: file.name, directory: folder.url, credentials: c) { _, _ in }
        guard let again = try await store.snapshot().latest else { throw Check.mismatch("missing restore source") }
        let changed = try await store.restore(again.id, rename: true)
        try expect(changed.last != file.name, "safe auto rename")
        let activeFolder = try await ProviderDAVWrites.require(folder.url, c)
        try await store.routeDelete(activeFolder, key: "folder-elsewhere", recursive: true, lookup: { _ in nil }) {
            throw Check.mismatch("protected folder bypassed")
        }
        guard let movedFolder = try await store.snapshot().latest else { throw Check.mismatch("missing archived folder") }
        try await DAVFiles.createFolder(endpoint: c.endpoint, username: c.username, password: c.password,
                                        directory: c.endpoint, name: "Restored")
        let later = try await store.restore(movedFolder.id, parent: ["Restored"], rename: true)
        let restoredRules = try await store.snapshot(rulesOnly: true)
        try expect(restoredRules.versionRule(for: later + ["test.txt"])?.history == FinderVersionPolicy(), "alternate restore preserved history")
        try expect(restoredRules.versionRule(for: ["Versions", "test.txt"]) != nil, "original protection retained")
        print("Account isolation, autosave coalescing, locked history, import handling, expiry cap and alternate rules verified")
        try await guardrailChecks(c, work)
    }

    private static func guardrailChecks(_ c: DAVAccessCredentials, _ work: URL) async throws {
        let root = work.appendingPathComponent("guardrails")
        let store = ProtectedTrash(c, base: root)
        let now = Date()
        for (event, limit) in [(FinderSafetyHold.Event.overwrite, 30), (.remove, 30), (.suffix, 8), (.tree, 1), (.empty, 1)] {
            for i in 1..<limit {
                try store.checkRisk(event, url: c.endpoint.appendingPathComponent("trial-\(i)"), at: now)
            }
            let pending = c.endpoint.appendingPathComponent("trial-final")
            do {
                try store.checkRisk(event, url: pending, at: now)
                throw Check.mismatch("safety threshold did not stop a write")
            } catch ProtectedTrash.Failure.safety {}
            let after = ProtectedTrash(c, base: root)
            guard let hold = try await after.snapshot(rulesOnly: true).safetyHold else { throw Check.mismatch("missing safety hold") }
            try expect(hold.event == event, "safety reason")
            if event == .tree {
                try after.requireSafeWrite()
                try expect(try after.blocksRemoval(pending), "held folder must be retained")
                try expect(try after.blocksRemoval(pending.appendingPathComponent("child")), "protect children")
                try expect(try !after.blocksRemoval(c.endpoint.appendingPathComponent("other")), "unrelated paths remain writable")
                do {
                    try after.checkRisk(.tree, url: c.endpoint.appendingPathComponent("other"), count: 50, at: now)
                    throw Check.mismatch("second large deletion must fail without replacing the hold")
                } catch ProtectedTrash.Failure.pendingTreeReview {}
                try expect(try after.blocksRemoval(pending), "original hold was lost")
                try after.requireSafeWrite()
                try after.checkRisk(.remove, url: c.endpoint.appendingPathComponent("other"), at: now)
            }
            do {
                try after.resumeWrites(UUID(), allowOnce: true, at: now)
                throw Check.mismatch("stale review")
            } catch ProtectedTrash.Failure.invalidReview {}
            try after.resumeWrites(hold.id, allowOnce: true, at: now)
            try after.requireSafeWrite()
            if hold.singleException {
                try after.checkRisk(event, url: pending, at: now)
                do {
                    try after.checkRisk(event, url: pending, at: now)
                    throw Check.mismatch("one-time approval was reusable")
                } catch ProtectedTrash.Failure.safety {}
                let second = try await after.snapshot().safetyHold!
                try after.resumeWrites(second.id, allowOnce: false, at: now)
            }
        }
        try store.checkRisk(.pause, url: c.endpoint)
        do { try store.requireSafeWrite(); throw Check.mismatch("manual hold ignored") }
        catch ProtectedTrash.Failure.safety {}
        print("Safety hold persistence, one-time review and burst detection verified")
    }
}
