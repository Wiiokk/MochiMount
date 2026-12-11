import Foundation
import Testing
@testable import KCloudPlus

@MainActor private final class UpdateResults {
    var paths: [String] = []
    var messages: [String] = []
}

struct FolderUpdateTests {
    @Test func incrementalDeliveryPreservesCloudOnlyFilesAndDetectsSameSizeRaces() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/upload_server.py")
        let server = Process()
        let pipe = Pipe()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = [fixture.path]
        server.standardOutput = pipe
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        let port = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let base = try #require(URL(string: "http://127.0.0.1:\(port)"))
        let endpoint = base.appendingPathComponent("folder-update"), remote = endpoint.appendingPathComponent("Project")
        let c = DAVAccessCredentials(endpoint: endpoint, username: "fixture", password: "fixture", connectionID: UUID().uuidString)
        func put(_ path: String, _ bytes: String) async throws {
            var request = URLRequest(url: remote.appendingPathComponent(path))
            request.httpMethod = "PUT"
            request.httpBody = Data(bytes.utf8)
            _ = try await URLSession.shared.data(for: request)
        }
        func get(_ url: URL) async throws -> String {
            String(decoding: try await URLSession.shared.data(from: url).0, as: UTF8.self)
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let local = tmp.appendingPathComponent("local/Project"), finder = tmp.appendingPathComponent("finder")
        for path in [local.appendingPathComponent("nested"), local.appendingPathComponent("new/empty"), finder.appendingPathComponent("Project")] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        }
        for (path, content) in ["nested/keep": "abc", "nested/change": "local", "race": "new",
                                "park-race.bin": "new", "nested/skip": "ignore", "new/file": "add", "local-race": "first"] {
            try Data(content.utf8).write(to: local.appendingPathComponent(path))
        }
        for (path, content) in ["nested/keep": "abc", "nested/change": "before", "race": "old",
                                "park-race.bin": "old", "cloud-only/file": "stay"] { try await put(path, content) }
        let plan = try await UploadPreflight.inspect(sources: [local], destination: finder, root: finder, endpoint: endpoint)
        let row = try #require(plan.items.first)
        #expect(row.existingFolderName == "Project" && row.name == "Project (2)")
        let root = try await ProviderDAVWrites.require(remote, c)
        var visited: [String] = []
        var update = try await FolderUpdate.compare(row, root: root) { url in
            visited.append(url.lastPathComponent)
            return try await DAVFiles.list(endpoint: endpoint, username: c.username, password: c.password,
                                           directory: url, requireComplete: true)
        }
        #expect(Set(visited) == ["Project", "nested"])
        #expect(try await get(base.appendingPathComponent("update-read-count")) == "0")
        #expect(update.entries.first { $0.path == "nested/keep" }?.kind == .uncertain)
        #expect(update.entries.first { $0.path == "nested/change" }?.kind == .changed)
        #expect(update.entries.first { $0.path == "cloud-only" }?.kind == .cloudOnly)
        #expect(Set(update.selected.map(\.path)) == ["new/empty", "new/file", "nested/skip", "local-race"])
        for i in update.entries.indices {
            if update.entries[i].canVerify {
                update.entries[i] = try await update.verify(update.entries[i], source: row, credentials: c)
                update.entries[i].selected = update.entries[i].canSelect
            } else if update.entries[i].path == "nested/skip" { update.entries[i].selected = false }
        }
        #expect(update.entries.first { $0.path == "nested/keep" }?.kind == .identical)
        #expect(update.selected.filter { $0.kind == .changed }.count == 3)
        try Data("changed source".utf8).write(to: local.appendingPathComponent("local-race"))
        try await put("race", "zzZ") // Same size and same opaque ETag as the reviewed original.
        let changed = try #require(update.entries.first { $0.path == "nested/change" })
        let original = try #require(changed.remote)
        let localFile = local.appendingPathComponent(changed.path)
        await #expect(throws: ProviderWriteError.self) {
            try await ProviderDAVWrites.replace(original, to: original.url, contents: localFile, c,
                reviewedFingerprint: changed.remoteProof, beforeUpload: { throw ProviderWriteError.readOnly },
                warning: { _ in }, progress: { _, _ in })
        }
        await #expect(throws: CancellationError.self) {
            try await ProviderDAVWrites.replace(original, to: original.url, contents: localFile, c,
                reviewedFingerprint: changed.remoteProof, beforeCommit: { throw CancellationError() },
                warning: { _ in }, progress: { _, _ in })
        }
        #expect(try await get(original.url) == "before")
        let afterStop = try await DAVFiles.list(endpoint: endpoint, username: c.username, password: c.password,
                                                directory: original.url.deletingLastPathComponent())
        #expect(afterStop.allSatisfy { !$0.name.hasPrefix(".kcloud-") && !$0.name.hasPrefix("MochiMount-Recovery-") })
        let results = await UpdateResults()
        try await update.deliver(source: row, credentials: c, validate: {}, announce: { _ in },
                                 completed: {
            switch $0 {
            case .directory(let path), .file(let path, _, _): results.paths.append(path)
            }
        }, report: { results.messages.append($0) })
        let completed = await results.paths, errors = await results.messages
        #expect(Set(completed) == ["nested/change", "new", "new/file", "new/empty"])
        #expect(errors.count == 3 && errors.contains { $0.hasPrefix("local-race") } && errors.contains { $0.hasPrefix("park-race.bin") } && errors.contains { $0.hasPrefix("race") })
        #expect(try await DAVFiles.metadata(at: remote.appendingPathComponent("local-race"), credentials: c) == nil)
        #expect(try await get(remote.appendingPathComponent("race")) == "zzZ")
        #expect(try await get(remote.appendingPathComponent("park-race.bin")) == "xxx") // Changed during the original's parking MOVE.
        #expect(try await get(remote.appendingPathComponent("nested/change")) == "local")
        #expect(try await get(remote.appendingPathComponent("new/file")) == "add")
        #expect(try await get(remote.appendingPathComponent("cloud-only/file")) == "stay")
        #expect(try await DAVFiles.metadata(at: remote.appendingPathComponent("nested/skip"), credentials: c) == nil)
    }
}
