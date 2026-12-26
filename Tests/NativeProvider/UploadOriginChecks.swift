import Foundation

/// The system's contents file is a different inode from the visible file in every case.
@main enum UploadOriginChecks {
    static func main() async throws {
        let folderURL = URL(string: "https://example.invalid/webdav/folder")!
        let created = Date(timeIntervalSince1970: 1000)
        func folder(_ date: Date?) -> DAVEntry {
            DAVEntry(url: folderURL, name: "folder", isDirectory: true, size: nil,
                     createdAt: date, modifiedAt: nil, etag: nil)
        }
        let proofOfFolder = PendingFolderCreation(entry: folder(created), recorded: created)
        precondition(proofOfFolder.matches(folder(created), target: folderURL, now: created))
        precondition(!proofOfFolder.matches(folder(nil), target: folderURL, now: created))
        precondition(!proofOfFolder.matches(folder(created.addingTimeInterval(1)), target: folderURL, now: created))
        precondition(!proofOfFolder.matches(folder(created), target: folderURL, now: created.addingTimeInterval(901)))
        precondition(!proofOfFolder.matches(folder(created), target: folderURL.appendingPathComponent("other"), now: created))
        let fm = FileManager.default
        let scratch = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let server = URL(string: CommandLine.arguments[2])!
        let root = scratch.appendingPathComponent("cloud", isDirectory: true)
        let outside = scratch.appendingPathComponent("cloud-other", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        let contents = scratch.appendingPathComponent("file-provider-clone")
        let bytes = Data(repeating: 0x67, count: 12 * 1024 * 1024)
        try bytes.write(to: contents)
        func visible(_ name: String) throws -> URL {
            let file = root.appendingPathComponent(name)
            try fm.copyItem(at: contents, to: file)
            return file
        }
        func credentials(_ scope: String) -> DAVAccessCredentials {
            .init(endpoint: server.appendingPathComponent(scope), username: "fixture", password: "fixture", connectionID: "fixture")
        }
        func get(_ path: String) async throws -> (Data, Int) {
            let (data, response) = try await URLSession.shared.data(from: server.appendingPathComponent(path))
            return (data, (response as! HTTPURLResponse).statusCode)
        }
        func wait(_ test: () async throws -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(6)
            while try await !test() {
                precondition(ContinuousClock.now < deadline, "Timed out waiting for a synthetic transfer")
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        @Sendable func send(_ c: DAVAccessCredentials, _ origin: ProviderUploadOrigin,
                            beforeCommit: @escaping @Sendable () throws -> Void = {}) -> Task<DAVEntry, Error> {
            let task = Task {
                defer { origin.finish() }
                let entry = try await ManagedUpload.send(file: contents, name: "file", directory: c.endpoint, credentials: c,
                    beforeCommit: { try origin.beginCommit(); try beforeCommit() }, progress: { _,_ in })
                try Task.checkCancellation() // Finder must still be able to write the creation receipt.
                return entry
            }
            origin.attach { task.cancel() }
            return task
        }

        // Restore the receipt format also written by earlier versions after the final MOVE.
        let oldReceipt = try JSONDecoder().decode(CreationReceipt.self, from: Data(#"{"id":"same-template","version":"AQ=="}"#.utf8))
        let scope = credentials("replay-proof")
        let payload = scratch.appendingPathComponent("replayed-document")
        let uploaded = Data("version-A".utf8), edited = Data("version-B".utf8)
        try uploaded.write(to: payload)
        let remote = try await ManagedUpload.send(file: payload, name: "file", directory: scope.endpoint, credentials: scope) { _, _ in }
        func acceptsReceipt(_ local: URL?) async throws -> Bool {
            try await oldReceipt.acceptsReplay(id: "same-template", version: Data([1]), existing: remote,
                directory: false, contents: local, credentials: scope)
        }
        let identical = try await acceptsReceipt(payload)
        let bodyless = try await acceptsReceipt(nil)
        precondition(identical && bodyless)
        try edited.write(to: payload)
        do {
            _ = try await acceptsReceipt(payload)
            fatalError("A replay must not acknowledge changed Finder contents")
        } catch DAVFileError.exists {}
        let unchanged = try await get("replay-proof/file").0
        let localAfterConflict = try Data(contentsOf: payload)
        precondition(unchanged == uploaded && localAfterConflict == edited)
        print("A replayed creation receipt verified the supplied Finder bytes and preserved both versions on conflict")

        let copied = try visible("copied")
        let keep = ProviderUploadOrigin()
        keep.watch(file: copied, root: root)
        try fm.copyItem(at: copied, to: outside.appendingPathComponent("copied"))
        try fm.moveItem(at: copied, to: root.appendingPathComponent("renamed-in-cloud"))
        let copyEntry = try await send(credentials("origin-copy"), keep).value
        let delivered = try await get("origin-copy/file")
        precondition(delivered.1 == 200 && delivered.0 == bytes && copyEntry.size == Int64(bytes.count))
        print("Copy-out and rename within the domain preserve the upload")

        let moved = try visible("moved")
        let active = ProviderUploadOrigin()
        active.watch(file: moved, root: root)
        let upload = send(credentials("origin-slow"), active)
        try await wait { try await Int(String(decoding: get("slow-count").0, as: UTF8.self)) ?? 0 > 0 }
        let movedOut = outside.appendingPathComponent("moved")
        try fm.moveItem(at: moved, to: movedOut)
        do { _ = try await upload.value; fatalError("Moving an in-flight item out must cancel its PUT") } catch is CancellationError {}
        let removed = try await get("origin-slow/file")
        let outsideBytes = try Data(contentsOf: movedOut)
        precondition(removed.1 == 404 && outsideBytes == bytes)
        try await Task.sleep(for: .milliseconds(150))
        let read = try await get("slow-count")
        precondition((Int(String(decoding: read.0, as: UTF8.self)) ?? Int.max) < bytes.count)
        print("Move-out interrupted a real slow PUT before the server received the file")

        let deleted = try visible("deleted")
        let before = ProviderUploadOrigin()
        before.watch(file: deleted, root: root)
        let c = credentials("origin-before")
        do {
            _ = try await ManagedUpload.send(file: contents, name: "file", directory: c.endpoint, credentials: c,
                beforeCommit: { try FileManager.default.removeItem(at: deleted); try before.beginCommit() }, progress: { _, _ in })
            fatalError("An unlink immediately before commit must reject MOVE")
        } catch is CancellationError {}
        before.finish()
        let notCommitted = try await get("origin-before/file")
        let stages = try await get("stage-count")
        precondition(notCommitted.1 == 404 && stages.0 == Data("0".utf8))
        print("Pre-commit unlink blocked publication and removed the staged file")

        let lateVisible = try visible("late")
        let late = ProviderUploadOrigin()
        late.watch(file: lateVisible, root: root)
        let entry = try await send(credentials("origin-after"), late) {
            try FileManager.default.moveItem(at: lateVisible, to: outside.appendingPathComponent("late"))
            late.cancel() // A system Progress.cancel can race with the vnode event.
        }.value
        let committed = try await get("origin-after/file")
        precondition(entry.size == Int64(bytes.count) && committed.0 == bytes)
        print("Post-commit cancellation preserved the verified item for Finder's subsequent deletion")

        let subfolder = root.appendingPathComponent("folder")
        try fm.createDirectory(at: subfolder, withIntermediateDirectories: false)
        let child = subfolder.appendingPathComponent("child")
        try Data([1]).write(to: child)
        let ancestor = ProviderUploadOrigin()
        ancestor.watch(file: child, root: root)
        let waiting = Task { try await Task.sleep(for: .seconds(5)) }
        ancestor.attach { waiting.cancel() }
        try fm.moveItem(at: subfolder, to: outside.appendingPathComponent("folder"))
        do { try await waiting.value; fatalError("Moving an ancestor out should stop the child's transfer") } catch is CancellationError {}
        ancestor.finish()
        print("Ancestor move-out also cancelled the child's active operation")

        let registry = ProviderPendingWrites()
        let key = ProviderPendingWrites.Key(domain: "fixture", item: "system-template")
        let provisional = ProviderUploadOrigin()
        precondition(registry.beginOperation(key.domain))
        precondition(registry.beginOperation(key.domain))
        registry.endOperation(key.domain)
        precondition(!registry.beginRevoke(key.domain))
        precondition(registry.beginRevoke("another"))
        precondition(!registry.beginOperation("another"))
        registry.endRevoke("another")
        registry.endOperation(key.domain)
        precondition(registry.beginRevoke(key.domain))
        precondition(!registry.beginRevoke(key.domain))
        precondition(!registry.beginOperation(key.domain))
        registry.endRevoke(key.domain)
        registry.insert(provisional, for: key)
        precondition(!registry.beginRevoke(key.domain))
        let inFlight = Task {
            defer { registry.remove(provisional, for: key) }
            try await Task.sleep(for: .seconds(5))
        }
        provisional.attach { inFlight.cancel() }
        let interrupted = await registry.beginDelete(key)
        precondition(interrupted.isEmpty)
        do { try await inFlight.value; fatalError("Explicit deletion should stop an active write") } catch is CancellationError {}
        let replay = ProviderUploadOrigin()
        registry.insert(replay, for: key)
        do { try replay.beginCommit(); fatalError("A concurrent replay cannot publish over a live delete") } catch is CancellationError {}
        registry.remove(replay, for: key)
        precondition(!registry.beginRevoke(key.domain))
        registry.endDelete(key)
        precondition(registry.beginRevoke(key.domain))
        registry.endRevoke(key.domain)
        print("Detaching excluded during active operations, writes and deletes, isolated by domain")
        let published = ProviderUploadOrigin()
        registry.insert(published, for: key)
        try published.beginCommit()
        let finalize = Task {
            try await Task.sleep(for: .milliseconds(80))
            published.recordReceipt(id: "stable-id", version: Data([7]))
            registry.remove(published, for: key)
        }
        published.attach { finalize.cancel() }
        let sealed = await registry.beginDelete(key)
        registry.endDelete(key)
        try await finalize.value
        precondition(sealed.count == 1 && sealed[0].id == "stable-id" && sealed[0].version == Data([7]))
        print("Explicit delete cancelled pre-commit work, blocked replay and awaited the precise committed version")
    }
}
