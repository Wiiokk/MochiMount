import Foundation
import Testing
@testable import KCloudPlus

struct BackupEngineTests {
    @Test func incrementalAppendVerifyAndPreserveOnDeletion() async throws {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/upload_server.py")
        let process = Process(), out = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path]
        process.standardOutput = out
        try process.run()
        defer { process.terminate(); process.waitUntilExit() }
        let port = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let endpoint = try #require(URL(string: "http://127.0.0.1:\(port)/folder-update"))
        let c = DAVAccessCredentials(endpoint: endpoint, username: "fake", password: "fake", connectionID: UUID().uuidString)
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let source = base.appendingPathComponent("files")
        let journal = base.appendingPathComponent("proofs")
        try FileManager.default.createDirectory(at: source.appendingPathComponent("empty"), withIntermediateDirectories: true)
        let file = source.appendingPathComponent("report.txt")
        try Data("v1".utf8).write(to: file)
        try Data("lock".utf8).write(to: source.appendingPathComponent("~$Word.docx"))
        try Data("excluded".utf8).write(to: source.appendingPathComponent("build.EXE"))
        func backup() async throws -> BackupReceipt {
            try await BackupEngine.run(source: source, target: ["Project"], archive: "Backup", exclusions: ["*.exe"],
                                       journal: journal, credentials: c)
        }
        let first = try await backup()
        #expect(first.verified == 1 && first.uploaded == 1 && first.ignored == 2)
        let old = endpoint.appendingPathComponent("Project/Backup").appendingPathComponent(try #require(first.batch))
        let dir = try await DAVFiles.metadata(at: old.appendingPathComponent("empty"), credentials: c)
        #expect(dir?.isDirectory == true)
        let repeatRun = try await backup()
        #expect(repeatRun.unchanged == 2 && repeatRun.uploaded == 0 && repeatRun.batch == nil)
        let index = journal.appendingPathComponent(BackupEngine.indexKey("report.txt"))
        let good = try Data(contentsOf: index)
        let candidate = index.appendingPathExtension("pending")
        let confirmed = try JSONDecoder().decode(BackupEngine.Checkpoint.self, from: good)
        let pending = BackupEngine.Checkpoint(original: confirmed.original, stamp: confirmed.stamp, destination: confirmed.destination,
                                              digest: confirmed.digest, verifiedAt: nil, etag: nil, modifiedAt: nil)
        try JSONEncoder().encode(pending).write(to: candidate)
        let resumed = try await backup()
        #expect(resumed.verified == 1 && resumed.uploaded == 0 && !FileManager.default.fileExists(atPath: candidate.path))
        try Data("v2".utf8).write(to: file)
        let afterRecovery = try Data(contentsOf: index)
        do {
            _ = try await BackupEngine.run(source: source, target: ["Project"], archive: "Backup", exclusions: ["*.exe"],
                                           journal: journal, credentials: c, beforeCommit: {
                if FileManager.default.fileExists(atPath: candidate.path) { throw CancellationError() }
            })
            Issue.record("Commit should be rejected when protection takes effect")
        } catch { }
        #expect(FileManager.default.fileExists(atPath: candidate.path))
        #expect(try Data(contentsOf: index) == afterRecovery)
        let second = try await backup()
        #expect(second.uploaded == 1 && second.verified == 1 && second.batch != first.batch)
        try FileManager.default.removeItem(at: file)
        let last = try await backup()
        #expect(last.uploaded == 0)
        let oldContent = try await URLSession.shared.data(from: old.appendingPathComponent("report.txt")).0
        #expect(oldContent == Data("v1".utf8))
        let exported = String(decoding: try BackupEngine.export(journal), as: UTF8.self)
        #expect(!exported.contains("excluded") && !exported.contains(base.path) && !exported.contains(c.connectionID))
        let batch = try #require(second.batch)
        #expect(exported.contains("report.txt") && exported.contains(batch))
    }

    @Test func scopeAndTemporaryFilesStayOutsideBackup() throws {
        #expect(!BackupEngine.valid(source: URL(fileURLWithPath: "/Users/sample"), provider: URL(fileURLWithPath: "/Users/sample/Library/CloudStorage/test")))
        #expect(BackupEngine.Exclude.matches("资料/附件.PNG", rules: BackupEngine.Exclude.parsed("*.png,*.txt")))
        #expect(BackupEngine.Exclude.matches("Photos/IMG.crdownload", rules: []))
        #expect(!BackupEngine.Exclude.matches("资料/附件.png.txt", rules: ["*.png"]))
        let name = BackupEngine.archiveName("资料//照片", id: UUID())
        #expect(!name.contains("/") && name.count > 8)
    }

    @Test func replacementAtSamePathIsNotAutomaticallyAuthorized() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let source = base.appendingPathComponent("selected")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let rule = BackupRule(id: UUID(), account: "one", sourceName: "selected", bookmark: Data([0]), target: [],
                              identity: try .init(source))
        try rule.verifyIdentity(source)
        try FileManager.default.moveItem(at: source, to: base.appendingPathComponent("old"))
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        #expect(throws: (any Error).self) { try rule.verifyIdentity(source) }
        #expect(BackupEngine.Exclude.matches("project/.env", rules: BackupEngine.Exclude.parsed(rule.exclude)))
        #expect(BackupEngine.Exclude.matches("project/.env.local", rules: BackupEngine.Exclude.parsed(rule.exclude)))
    }

    @Test func schedulerDoesNotRepeatCompletedTasksOrRunPausedRules() throws {
        let now = Date()
        var plan = BackupRule(id: UUID(), account: "one", sourceName: "docs", bookmark: Data([0]), target: [])
        #expect(!plan.due(now: now, mounted: true))
        plan.schedule = .changes
        #expect(plan.due(now: now, mounted: false))
        plan.latest = BackupReceipt(finished: now)
        #expect(!plan.due(now: now.addingTimeInterval(299), mounted: true))
        #expect(plan.due(now: now.addingTimeInterval(300), mounted: true))
        plan.schedule = .attached
        #expect(!plan.due(now: now, mounted: false))
        #expect(plan.due(now: now, mounted: true))
        plan.enabled = false
        #expect(!plan.due(now: now, mounted: true))
    }
}
