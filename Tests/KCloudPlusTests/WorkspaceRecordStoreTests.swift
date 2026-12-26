import Foundation
import Testing
@testable import KCloudPlus

struct WorkspaceRecordStoreTests {
    private func fixture() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test func malformedFileIsProtectedWithoutBlockingOtherRecords() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let bad = root.appendingPathComponent("upload-evidence.json")
        let good = root.appendingPathComponent("upload-batches.json")
        let damaged = Data("{incomplete".utf8)
        try damaged.write(to: bad)
        let store = WorkspaceRecordStore()
        let a: [String: Int]? = store.load(bad)
        let b: [String: Int]? = store.load(good)
        #expect(a == nil && b == nil)
        #expect(store.problem.contains("上传核验"))
        #expect(!store.save(["new": 1], to: bad))
        #expect(!store.save(["new": 1], to: bad, mode: .retry))
        #expect(try Data(contentsOf: bad) == damaged)
        #expect(store.save(["first": 1], to: good))
        #expect(store.save(["second": 2], to: good))
        #expect(store.unsaved.isEmpty && !store.problem.isEmpty)
        let attrs = try FileManager.default.attributesOfItem(atPath: good.path)
        #expect(attrs[.posixPermissions] as? Int == 0o600)
        let reopened: [String: Int]? = WorkspaceRecordStore().load(good)
        #expect(reopened == ["second": 2])
    }

    @Test func unexpectedFileTypeAndExternalReplacementCannotBeOverwritten() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("recent-cloud-uploads.json")
        let link = root.appendingPathComponent("hidden-finder-transfers.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let store = WorkspaceRecordStore()
        let _: [String: Int]? = store.load(link)
        let _: [String: Int]? = store.load(file)
        #expect(!store.save(["a": 1], to: link))
        #expect(store.save(["a": 1], to: file))
        let external = try JSONEncoder().encode(["b": 2])
        try external.write(to: file, options: .atomic)
        #expect(!store.save(["c": 3], to: file))
        #expect(try Data(contentsOf: file) == external)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == file.path)
        #expect(store.unsaved.isEmpty)
    }

    @Test func failedWriteWaitsForExplicitRetryOfCurrentValue() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("store")
        let file = folder.appendingPathComponent("upload-batches.json")
        let store = WorkspaceRecordStore()
        let _: [String: Int]? = store.load(file)
        #expect(store.problem.isEmpty)
        try Data().write(to: folder)
        #expect(!store.save(["old": 1], to: file))
        #expect(store.unsaved == [file])
        try FileManager.default.removeItem(at: folder)
        #expect(!store.save(["later": 2], to: file))
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(store.save(["current": 3], to: file, mode: .retry))
        #expect(store.problem.isEmpty)
        let reloaded: [String: Int]? = WorkspaceRecordStore().load(file)
        #expect(reloaded == ["current": 3])
    }

    @Test func failedClearIsNotQueuedAsAnImplicitRetry() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("archived-sync-issues.json")
        let store = WorkspaceRecordStore()
        let _: [String: Double]? = store.load(file)
        #expect(store.save(["old": 1.0], to: file))
        let original = try Data(contentsOf: file)
        #expect(!store.save(["failed": Double.nan], to: file, mode: .clearIssues))
        #expect(store.unsaved.isEmpty)
        #expect(store.problem.contains("问题仍保留"))
        #expect(try Data(contentsOf: file) == original)
        #expect(store.save(["old": 1.0, "new": 2.0], to: file, mode: .clearIssues))
        #expect(store.problem.isEmpty)
    }

    @MainActor @Test func failedClearKeepsOriginalIssueAndCorruptArchive() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("settings.json")
        let account = UUID().uuidString
        let profile = ConnectionProfile(endpoint: URL(string: "https://example.test/dav")!,
                                        username: "fixture", credentialID: account)
        try JSONEncoder().encode(AppConfiguration(profile: profile)).write(to: config)
        let archive = root.appendingPathComponent("archived-sync-issues.json")
        let original = Data("{".utf8)
        try original.write(to: archive)
        let model = WorkspaceModel(cloud: CloudModel(file: config), historyFile: root.appendingPathComponent("uploads.json"))
        model.recordDownload(id: UUID(), account: account, name: "file", state: .failed, bytesDone: 0, totalBytes: 1)
        let issue = try #require(model.syncIssues.first)
        model.clearIssues([issue.eventKey])
        #expect(model.recordProblem.contains("已清除记录"))
        #expect(!model.canRetryRecordSave)
        #expect(model.issueActionMessage.contains("仍保留"))
        #expect(model.syncIssues == [issue] && model.clearedSyncIssues.isEmpty)
        #expect(model.persistenceProblem.isEmpty)
        model.retryRecordSave()
        #expect(try Data(contentsOf: archive) == original)
    }
}
