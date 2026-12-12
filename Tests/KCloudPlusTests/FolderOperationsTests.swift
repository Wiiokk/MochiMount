import Foundation
import Security
import Testing
@testable import KCloudPlus

struct FolderOperationsTests {
    let root = URL(string: "https://example.net/dav/project/")!
    private func entry(_ path: String, folder: Bool = false, size: Int64? = nil, tag: String? = nil) -> DAVEntry {
        let url = root.appendingPathComponent(path, isDirectory: folder)
        return .init(url: url, name: url.lastPathComponent, isDirectory: folder, size: size,
                     createdAt: nil, modifiedAt: nil, etag: tag)
    }
    @Test func treeScanIncludesNestedAndReportsUnknownAndDenied() async throws {
        let nested = entry("art", folder: true)
        let blocked = entry("locked", folder: true)
        let child = entry("art/vectors", folder: true)
        let tree = [root: [nested, blocked, entry("cover", size: 8)],
                    nested.url: [child, entry("art/preview", size: 4)],
                    child.url: [entry("art/vectors/logo", size: 100), entry("art/vectors/unknown")]]
        let result = try await CloudFolderScan.walk(root) { url in
            guard let rows = tree[url] else { throw DAVProbeError.http(403) }
            return rows
        } report: { _ in }
        #expect(result.bytes == 112)
        #expect(result.subfolders[nested.url] == 104)
        #expect(result.fileCount == 4 && result.directoryCount == 3)
        #expect(result.unreadable == 1 && result.unknownSizes == 1)
        #expect(result.largest.map(\.name) == ["logo", "cover", "preview"])
    }
    @Test func onlyRetriesUncountedSubtreeWithoutDuplicatingSiblings() async throws {
        let a = entry("art", folder: true), b = entry("art/private", folder: true)
        let empty = entry("empty", folder: true), unknown = entry("unknown", folder: true)
        let tree = [root: [a, empty, unknown], a.url: [b, entry("art/ok", size: 2)],
                    empty.url: [], unknown.url: [entry("unknown/data")]]
        let partial = try await CloudFolderScan.walk(root) { url in
            guard let rows = tree[url] else { throw DAVProbeError.http(403) }
            return rows
        } report: { _ in }
        #expect(partial.isIncomplete(a.url) && partial.isIncomplete(unknown.url))
        #expect(!partial.isIncomplete(empty.url) && partial.subfolders[empty.url] == 0)
        let final = try await CloudFolderScan.walk(root, retrying: partial) { url in
            #expect(url == b.url)
            return [entry("art/private/project", size: 7)]
        } report: { _ in }
        #expect(final.fileCount == 3 && final.bytes == 9 && final.unreadable == 0)
        #expect(!final.isIncomplete(a.url) && final.subfolders[a.url] == 9)
        #expect(final.isIncomplete(unknown.url) && final.unknownSizes == 1)
    }
    @Test func watchStoresBaselineOnlyOnSuccessAndSurvivesRestart() throws {
        var watch = CloudFolderWatch(id: UUID(), url: root)
        watch.accept([entry("old", size: 1), entry("file", size: 2, tag: "a")], at: Date())
        #expect(watch.changes.isEmpty)
        watch.error = "offline"
        var loaded = try JSONDecoder().decode(CloudFolderWatch.self, from: JSONEncoder().encode(watch))
        loaded.accept([entry("new", size: 3), entry("file", size: 2, tag: "b")], at: Date())
        #expect(Set(loaded.changes.map(\.kind)) == ["新增", "移出", "修改"])
        #expect(loaded.error == nil)
        loaded.accept([entry("new", size: 3), entry("file", size: 2, tag: "b")], at: Date())
        #expect(loaded.changes.count == 3)
    }
    @Test func webDAVWeakTagPromotionDoesNotCreateAFolderChange() {
        var watch = CloudFolderWatch(id: UUID(), url: root)
        watch.accept([entry("x", size: 20, tag: "W/\"tag\"")], at: Date())
        watch.accept([entry("x", size: 20, tag: "\"tag\"")], at: Date())
        #expect(watch.changes.isEmpty)
    }
    @Test func unrepresentableRemoteTotalDoesNotWrap() async throws {
        let result = try await CloudFolderScan.walk(root) { _ in
            [entry("a", size: .max), entry("b", size: 1)]
        } report: { _ in }
        #expect(result.exceedsRange && result.bytes == .max && result.fileCount == 2)
    }
    @Test func folderActionsRejectMalformedOrUnrelatedTickets() {
        let id = UUID()
        let url = FinderVerificationTarget.launchURL(ticket: id, purpose: "scanfolder")
        #expect(FinderVerificationTarget.ticket(from: url, purpose: "scanfolder") == id)
        #expect(FinderVerificationTarget.ticket(from: url) == nil)
        #expect(FinderVerificationTarget.ticket(from: URL(string: url.absoluteString + "?url=https://bad.invalid")!, purpose: "scanfolder") == nil)
    }
    @Test func batchesRequireEveryOriginalMemberAndPreserveFailure() {
        let first = UUID(), second = UUID(), batchID = UUID(), now = Date()
        func item(_ id: UUID, _ result: UploadBatch.Result) -> UploadBatch.Item {
            .init(id: id, name: "File", result: result, date: now, detail: "", folderID: nil)
        }
        var batch = UploadBatch(id: batchID, origin: .finder, target: "root", targetName: "root", began: now, updated: now,
                                items: [item(first, .verified), item(second, .waiting)])
        let rule = BatchAlertRule(batchID: batchID, members: [first,second], notify: true, awake: true)
        #expect(rule.results(in: batch) == nil)
        batch.items = [item(first, .verified)]
        #expect(rule.results(in: batch) == nil)
        batch.items += [item(second, .failed), item(UUID(), .uploading)]
        #expect(rule.results(in: batch) == [.verified, .failed])
    }
    @Test func authFailureDoesNotGroupWritePermissionsOrNetworkErrors() {
        #expect(ReconnectReason.recognizes(DAVProbeError.http(401)))
        #expect(ReconnectReason.recognizes(QuietKeychain.problem(errSecInteractionNotAllowed)))
        #expect(!ReconnectReason.recognizes(DAVProbeError.http(403)))
        #expect(!ReconnectReason.recognizes(URLError(.notConnectedToInternet)))
    }
}
