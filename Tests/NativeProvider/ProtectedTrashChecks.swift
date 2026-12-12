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
    }
}
