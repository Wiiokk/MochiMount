import Foundation
import Testing
@testable import KCloudPlus

struct BrowserAndOfflineTests {
    private let endpoint = URL(string: "https://example.net/webdav")!

    @Test func browserDeletionRequiresTheCurrentDomainAndSkipsVault() throws {
        let rules = FinderTrashSnapshot(folders: [.init(id: UUID(), item: "123", path: ["a", "b"], enhancedVerification: true)],
                                        items: [], reservedDirectory: "private")
        let root = URL(fileURLWithPath: "/Users/test/Library/CloudStorage/123", isDirectory: true)
        let path = try BrowserSafety.relative(endpoint.appendingPathComponent("a/b/测试 .txt"), endpoint: endpoint)
        #expect(path == ["a", "b", "测试 .txt"])
        #expect(try BrowserSafety.finderSelection(path, in: root, rules: rules).lastPathComponent == "测试 .txt")
        #expect(rules.protects(path, directory: false))
        #expect(rules.protects(["a"], directory: true))
        #expect(rules.requiresVerification(path) && !rules.requiresVerification(["a", "bc"]))
        for unsafe in [[], ["private", "x"], [".."], ["a/b"]] {
            #expect(throws: DAVFileError.self) { try BrowserSafety.finderSelection(unsafe, in: root, rules: rules) }
        }
        for url in [endpoint, URL(string: "https://other.net/webdav/foo")!, URL(string:"https://example.net/webdav/a%2Fb")!] {
            #expect(throws: DAVFileError.self) { try BrowserSafety.relative(url, endpoint: endpoint) }
        }
        #expect(BrowserSafety.possibleVault(["MochiMount-回收区-" + UUID().uuidString, "file"]))
        #expect(!BrowserSafety.possibleVault(["MochiMount-回收区-照片"]))
    }

    @Test func offlineBatchesIgnoreDuplicateParentAndActiveRequests() throws {
        var folder = FinderOfflineFolder(id: "root", name: "test")
        for i in 0..<86 { folder.file(bytes: Int64(i), available: true) }
        for i in 0..<4 { folder.file(bytes: 30, available: false)
            folder.detail(id: "file\(i)", path: String(i), message: "", retry: i != 1, problem: true)
        }
        folder.detail(id: "file2", path: "same", message: "", retry: true, problem: true)
        folder.detail(id: "parent", targetsParent: true, path: "parent", message: "", retry: true, problem: true)
        #expect(folder.retryTargets.isEmpty && folder.readinessPercent == nil)
        folder.finished = true
        #expect(folder.retryTargets == ["file0", "file2", "file3"])
        #expect(folder.readinessPercent == 95 && folder.remainingBytes == 120)
        folder.unreadDirectories = 1
        #expect(folder.readinessPercent == nil)
        let restored = try JSONDecoder().decode(FinderOfflineFolder.self, from: JSONEncoder().encode(folder))
        #expect(restored.retryTargets == folder.retryTargets)
    }

    @Test func allocationExplainsEveryProtectedBlockIncludingOlderReports() throws {
        let usage = CacheDiskUsage(protectedBytes: 100, protection: ["同步中": 70])
        #expect(usage.protectedGroups.reduce(0) { $0 + $1.bytes } == 100)
        let old = try JSONDecoder().decode(CacheDiskUsage.self, from: Data(#"{"heldBytes":0,"reclaimableBytes":0,"protectedBytes":120,"isPartial":false}"#.utf8))
        #expect(old.protectedGroups.first?.bytes == 120)
    }
}
