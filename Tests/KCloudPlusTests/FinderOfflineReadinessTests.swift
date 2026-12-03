import FileProvider
import Foundation
import Testing
@testable import KCloudPlus

struct FinderOfflineReadinessTests {
    @Test func incompleteOrDatalessFolderNeverAppearsReady() {
        var folder = FinderOfflineFolder(id: "pin", name: "资料")
        #expect(!folder.isReady)
        folder.file(bytes: 10, available: true)
        folder.file(bytes: 20, available: false)
        folder.file(bytes: nil, available: false)
        folder.finished = true
        #expect(folder.files == 3 && folder.ready == 1 && folder.readyBytes == 10)
        #expect(folder.remainingBytes == 20 && !folder.bytesComplete && !folder.isReady)
        var empty = FinderOfflineFolder(id: "empty", name: "空目录", finished: true)
        #expect(empty.isReady && empty.bytesComplete)
        empty.waitingDirectories = 1
        #expect(!empty.isReady)
        empty.waitingDirectories = 0
        empty.unreadDirectories = 1
        #expect(!empty.isReady && !empty.bytesComplete)
    }

    @Test func largeFoldersKeepFailedItemsVisibleAndOverflowConservative() {
        var folder = FinderOfflineFolder(id: "pin", name: "资料")
        for index in 0..<80 { folder.detail(id: "m", targetsParent: true, path: String(index), message: "等待", retry: false, problem: false) }
        folder.detail(id: "failed", path: "failed", message: "失败", retry: true, problem: true)
        #expect(folder.detailCount == 81 && folder.problems == 1 && folder.details.count == 32)
        #expect(folder.details.contains { $0.target == "failed" && $0.canRetry })
        #expect(Set(folder.details.map(\.id)).count == 32)
        folder.file(bytes: .max, available: false)
        folder.file(bytes: 10, available: true)
        #expect(folder.remainingBytes == .max && folder.unknownSizes == 1)
    }

    @Test func pinRecordsSupportOlderVersionsAndAreIsolatedByAccount() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let first = NativeRetentionStore(account: "a", base: base), other = NativeRetentionStore(account: "b", base: base)
        #expect(try first.readinessPins().isEmpty)
        try first.set(.init("old"), pinned: true)
        try first.set(.init("dir"), pinned: true, name: "资料", isDirectory: true)
        try first.set(.init("file"), pinned: true, name: "文件", isDirectory: false)
        #expect(Set(try first.readinessPins().map(\.identifier)) == ["old", "dir"])
        #expect(try other.readinessPins().isEmpty)
        try first.set(.init("dir"), pinned: false)
        #expect(try first.readinessPins().map(\.identifier) == ["old"])
    }

    @Test func auditListingRejectsSilentlySkippedChildren() throws {
        let root = URL(string: "https://dav.test/folder")!
        let collection = "<d:response><d:href>/folder</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
        for extra in ["<d:response><d:href>/folder/secret</d:href><d:status>HTTP/1.1 403 Forbidden</d:status></d:response>",
                      "<d:response><d:href>https://elsewhere.test/file</d:href></d:response>"] {
            let data = Data(("<d:multistatus xmlns:d='DAV:'>" + collection + extra + "</d:multistatus>").utf8)
            #expect(try DAVFiles.parseListing(data, directory: root, endpoint: root).isEmpty)
            #expect(throws: (any Error).self) { try DAVFiles.parseListing(data, directory: root, endpoint: root, requireComplete: true) }
        }
    }
}
