import Foundation

/// The runner supplies credentials through stdin. It creates one unique child before performing any writes.
@main enum DAVWriteChecks {
    struct Login: Codable { let endpoint: URL; let username: String; let password: String; var account: String? }
    enum Check: Error { case mismatch(String) }
    static func expect(_ ok: Bool, _ operation: String) throws {
        if !ok { throw Check.mismatch(operation) }
    }
    static func main() async {
        do {
            if CommandLine.arguments.dropFirst().first == "recover" {
                let login = try JSONDecoder().decode(Login.self, from: FileHandle.standardInput.readDataToEndOfFile())
                guard let account = login.account else { throw Check.mismatch("missing recovery account") }
                await ProviderRecovery.recover(.init(endpoint: login.endpoint, username: login.username,
                                                    password: login.password, connectionID: account))
            } else { try await run() }
        } catch {
            // No credentials, server payloads, user paths, or signed URLs are emitted.
            let failure = error as NSError
            print("Native write checks failed", failure.domain, failure.code,
                  (error as? ProviderWriteError)?.localizedDescription ?? (error as? ProtectedTrash.Failure)?.localizedDescription ?? "")
            if case Check.mismatch(let stage) = error { print("Check:", stage) }
            exit(1)
        }
    }
    static func recoverInSeparateProcess(_ c: DAVAccessCredentials) throws {
        let child = Process()
        let pipe = Pipe()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["recover"]
        child.standardInput = pipe
        try child.run()
        let login = Login(endpoint: c.endpoint, username: c.username, password: c.password, account: c.connectionID)
        try pipe.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(login))
        try pipe.fileHandleForWriting.close()
        child.waitUntilExit()
        try expect(child.terminationStatus == 0, "recovery worker")
    }

    static func run() async throws {
        let login = try JSONDecoder().decode(Login.self, from: FileHandle.standardInput.readDataToEndOfFile())
        let original = DAVAccessCredentials(endpoint: login.endpoint, username: login.username, password: login.password, connectionID: UUID().uuidString)
        let owned = "KCloud-Write-" + UUID().uuidString.lowercased()
        let root = try DAVFiles.safeChildURL(endpoint: original.endpoint, directory: original.endpoint, name: owned)
        try expect(try await DAVFiles.metadata(at: root, credentials: original) == nil, "own namespace")
        try await DAVFiles.createFolder(endpoint: original.endpoint, username: original.username, password: original.password, directory: original.endpoint, name: owned)
        let c = DAVAccessCredentials(endpoint: root, username: login.username, password: login.password, connectionID: original.connectionID)
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: work) }
        var issue: Error?
        do {
            let e = try await ProviderDAVWrites.require(root, c)
            try expect(e.isDirectory, "confirmed new collection")
            if CommandLine.arguments.contains("--trash-smoke") {
                try await smokeTrash(c, work)
            } else {
                try await interruptedFolder(c, work)
                try await exercise(c, work)
                try await checkTrash(c, work)
            }
        } catch { issue = error }
        let ownedEntry = try await ProviderDAVWrites.require(root, original)
        try await DAVFiles.delete(endpoint: original.endpoint, username: original.username, password: original.password, entry: ownedEntry)
        print("Private test directory removed")
        if let issue { throw issue }
    }
    static func interruptedFolder(_ c: DAVAccessCredentials, _ work: URL) async throws {
        let source = work.appendingPathComponent("local-copy")
        let data = Data("same input".utf8)
        try data.write(to: source)
        let scope = "interrupted"
        let folder = c.endpoint.appendingPathComponent(scope)
        try await DAVFiles.createFolder(endpoint: c.endpoint, username: c.username, password: c.password,
                                        directory: c.endpoint, name: scope)
        let uploaded = try await ManagedUpload.sendRecorded(file: source, name: "one", directory: folder,
                                                             credentials: c, progress: { _, _ in })
        let current = try await ProviderDAVWrites.require(folder, c)
        let registry = FolderImports()
        let key = FolderImports.Path(account: "test", parts: [scope])
        registry.created(key, entry: current, proof: nil)
        registry.created(.init(account: "test", parts: [scope, "one"]), entry: uploaded.entry, proof: uploaded.proof)
        try expect(try await registry.interrupt(key) == nil, "completed folder must not trigger import cleanup")
        let origin = ProviderUploadOrigin()
        try registry.begin(.init(account: "test", parts: [scope, "two"]), origin: origin)
        origin.attach { registry.finish(origin); origin.finish() }
        guard let proof = try await registry.interrupt(key) else { throw Check.mismatch("active folder not recognized") }
        defer { registry.end(key, removed: true) }
        do {
            try registry.begin(.init(account: "test", parts: [scope, "late"]), origin: ProviderUploadOrigin())
            throw Check.mismatch("late upload admitted")
        } catch is CancellationError {}
        try await proof.verify(current, parked: false, login: c)
        let foreign = DAVEntry(url: folder.appendingPathComponent("foreign"), name: "foreign", isDirectory: false,
                               size: 8, createdAt: nil, modifiedAt: nil, etag: nil)
        do {
            try await proof.verify(current, parked: true, list: { _ in [uploaded.entry, foreign] },
                                   hash: { _ in uploaded.proof.sha256 })
            throw Check.mismatch("foreign child admitted")
        } catch ProviderWriteError.versionChanged {}
        do {
            try await proof.verify(current, parked: true, list: { _ in [uploaded.entry] }, hash: { _ in Data([0]) })
            throw Check.mismatch("changed file admitted")
        } catch ProviderWriteError.contentMismatch {}
        try await ProviderDAVWrites.delete(current, recursive: true, c, validateParked: {
            try await proof.verify($0, parked: true, login: c)
        })
        try expect(try await DAVFiles.metadata(at: folder, credentials: c) == nil, "remote partial folder removed")
        try expect(try Data(contentsOf: source) == data, "local original untouched")
        print("Interrupted folder cleanup verified, local copy intact, foreign or modified children rejected")
    }

    static func exercise(_ c: DAVAccessCredentials, _ work: URL) async throws {
        let a = work.appendingPathComponent("initial")
        let b = work.appendingPathComponent("edited")
        try Data("version one".utf8).write(to: a)
        try Data(repeating: 0x78, count: 65_811).write(to: b)
        let root = c.endpoint
        try await ManagedUpload.send(file: a, name: "original.bin", directory: root, credentials: c) { _, _ in }
        let source = try await ProviderDAVWrites.require(root.appendingPathComponent("original.bin"), c)
        print("Create verified",source.size ?? -1,"etag",source.etag != nil,"dates",source.modifiedAt != nil)
        do {
            try await ManagedUpload.send(file: b, name: source.name, directory: root, credentials: c) { _,_ in }
            throw Check.mismatch("name conflict")
        } catch DAVFileError.exists { }
        let newProof = try await ManagedUpload.fingerprint(b)
        var committedProof: UploadFingerprint?
        let updated = try await ProviderDAVWrites.replace(source, to: source.url, contents: b, c, verifyContents: true,
            record: { _, proof in committedProof = proof }, warning: { _ in print("Backup retained") }, progress: { _,_ in })
        try expect(updated.size == 65_811 && committedProof == newProof, "edit size and original fingerprint")
        let local = work.appendingPathComponent("downloaded")
        try await LocalCacheDownload.fetch(updated, credentials: c, to: local) { _,_ in }
        try expect(try Data(contentsOf: local) == Data(contentsOf: b), "edit content")
        print("Updated data verified")
        let copy = try await ProviderDAVWrites.saveConflict(file: a, preferred: source.name, parent: root, c: c) { _, _ in }
        let replayed = try await ProviderDAVWrites.saveConflict(file: a, preferred: source.name, parent: root, c: c,
            record: { _, proof in committedProof = proof }) { _, _ in }
        try expect(try await ManagedUpload.fingerprint(a) == committedProof, "conflict replay fingerprint")
        try expect(copy.url == replayed.url && copy.size == source.size, "idempotent conflict copy")
        try await ProviderDAVWrites.delete(copy, recursive: false, c)
        let recoveryName = "KCloud-Recovery-" + UUID().uuidString.lowercased()
        let backup = try DAVFiles.safeChildURL(endpoint: root, directory: root, name: recoveryName)
        var interrupted: ProviderRecovery? = try ProviderRecovery(updated.url, backup: backup, to: updated.url, deleting: false, credentials: c, backupSHA256: newProof.sha256)
        try await DAVFiles.move(updated, to: backup, credentials: c)
        try recoverInSeparateProcess(c)
        try expect(try await DAVFiles.metadata(at: backup, credentials: c) != nil, "cross-process live recovery lock")
        withExtendedLifetime(interrupted) {}
        interrupted = nil
        let other = DAVAccessCredentials(endpoint: c.endpoint, username: c.username, password: c.password, connectionID: UUID().uuidString)
        try recoverInSeparateProcess(other)
        await ProviderRecovery.recover(c) { throw ProviderWriteError.readOnly }
        try expect(try await DAVFiles.metadata(at: updated.url, credentials: c) == nil, "account change and read-only recovery guard")
        try recoverInSeparateProcess(c)
        let recovered = try await ProviderDAVWrites.require(updated.url, c)
        try expect(recovered.size == updated.size, "interrupted edit restored")
        for armed in [false, true] {
            let leaf = "MochiMount-Recovery-" + UUID().uuidString.lowercased()
            let slot = try DAVFiles.safeChildURL(endpoint: root, directory: root, name: leaf)
            let initial = try await ProviderDAVWrites.require(updated.url, c)
            var interruptedDelete: ProviderRecovery? = try ProviderRecovery(initial.url, backup: slot, to: nil,
                deleting: true, credentials: c, backupSHA256: newProof.sha256)
            try await DAVFiles.move(initial, to: slot, credentials: c)
            if armed { try interruptedDelete?.armDeletion() }
            withExtendedLifetime(interruptedDelete) {}
            interruptedDelete = nil
            try recoverInSeparateProcess(c)
            let stillParked = try await DAVFiles.metadata(at: slot, credentials: c)
            try expect((stillParked != nil) == armed, "restore only before an interrupted DELETE could have been sent")
            if let stillParked { try await DAVFiles.move(stillParked, to: initial.url, credentials: c) }
        }
        print("Pre-DELETE interruption restored, ambiguous DELETE left intact")
        print("Conflict copy and interrupted commit verified")
        do { _ = try await ProviderDAVWrites.replace(source, to: source.url, contents: a, c, warning: { _ in },progress:{ _,_ in })
            throw Check.mismatch("outdated version") } catch ProviderWriteError.versionChanged { }
        try await DAVFiles.createFolder(endpoint: root, username: c.username, password: c.password, directory: root, name: "Container")
        let folder = try await ProviderDAVWrites.require(root.appendingPathComponent("Container"), c)
        print("Folder version","etag",folder.etag != nil,"dates",folder.createdAt != nil,folder.modifiedAt != nil)
        let moved = try await ProviderDAVWrites.rename(try await ProviderDAVWrites.require(recovered.url, c), to: folder.url.appendingPathComponent("renamed.bin"), c)
        try expect(moved.size == 65_811,"moved")
        print("Move and rename verified")
        do {
            let current = try await ProviderDAVWrites.require(folder.url,c)
            try await ProviderDAVWrites.delete(current, recursive: false, c)
            throw Check.mismatch("non-recursive deletion")
        } catch ProviderWriteError.directoryNotEmpty { }
        print("Nonempty folder protected")
        try expect(try await DAVFiles.metadata(at:moved.url,credentials:c) != nil,"preserved child")
        try await ProviderDAVWrites.delete(try await ProviderDAVWrites.require(moved.url,c), recursive: false,c)
        print("File deletion verified")
        try await ProviderDAVWrites.delete(try await ProviderDAVWrites.require(folder.url,c), recursive: false,c)
        try expect(try await DAVFiles.list(endpoint: root, username: c.username, password: c.password, directory: root).isEmpty, "leftover backups")
        print("Nonrecursive deletion and cleanup verified")
    }
}
