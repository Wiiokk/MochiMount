import Foundation
import FileProvider
import Testing
@testable import KCloudPlus

struct FinderToolsTests {
    private func hit(_ path: String, dir: Bool = false, id: String? = nil) -> IndexHit {
        IndexHit(parts: path.components(separatedBy: "/"), directory: dir, size: dir ? nil : 600_000_000,
                 modified: Date(timeIntervalSince1970: 2_000_000), finderID: id)
    }

    @Test func folderChangesInvalidateDescendantsButPartialPagesDoNot() {
        let old = SearchIndex.Cache(rows: [hit("课件", dir: true),hit("课件/旧", dir: true),hit("课件/旧/index.pdf"),hit("其他")])
        let full = SearchIndex.updated(old, entries: [], truncated: false, scope: .listing(["课件"]))
        #expect(full.rows.map(\.id) == ["课件","其他"])
        let subset = SearchIndex.updated(old, entries: [], truncated: true, scope: .tree(["课件"]))
        #expect(subset.rows == old.rows && subset.partial)
        let newer = SearchIndex.updated(old, entries: [hit("课件/新.md")], truncated: false, scope: .listing(["课件"]))
        #expect(newer.rows.map(\.id) == ["课件/新.md","课件","其他"])
    }

    @Test func freshFinderIDsInvalidateStalePaths() {
        var appOnly = hit("云端")
        appOnly.fromListing = true
        let old = SearchIndex.Cache(rows: [hit("a", id: "moved"),hit("c", id: "gone"),appOnly])
        let moved = hit("b", id: "moved")
        let full = SearchIndex.updated(old, entries: [moved], truncated: false, scope: .finder)
        #expect(full.rows.map(\.id) == ["b","云端"])
        let partial = SearchIndex.updated(old, entries: [moved], truncated: true, scope: .finder)
        #expect(partial.rows.map(\.id) == ["b","c","云端"])
    }

    @Test func movedFinderDirectoryInvalidatesAppChildrenOnlyInThatFolder() {
        var oldFile = hit("目录/旧/文件")
        oldFile.fromListing = true
        var sibling = hit("目录-其他/旧/文件")
        sibling.fromListing = true
        let old = SearchIndex.Cache(rows: [hit("目录", dir: true, id: "folder"), oldFile, sibling])
        let moved = hit("新目录", dir: true, id: "folder")
        let partial = SearchIndex.updated(old, entries: [moved], truncated: true, scope: .finder)
        #expect(partial.rows == [moved, sibling])
        let full = SearchIndex.updated(old, entries: [], truncated: false, scope: .finder)
        #expect(full.rows == [sibling])
    }

    @Test func grammarKeepsUnknownStateOutOfOfflineResults() async throws {
        let now = Date(timeIntervalSince1970: 2_100_000)
        let filter = SearchCriteria("type:pdf,md size:>500MB 最近7天 已下载", now: now)
        var file = hit("毕业设计.PDF")
        #expect(!filter.matches(file))
        file.downloaded = true
        file.held = true
        #expect(filter.matches(file))
        #expect(!SearchCriteria("size:<500MB").matches(file))
        #expect(!SearchCriteria("最近1天", now: now).matches(file))
        #expect(!SearchCriteria("type:psd").matches(file))
        #expect(!SearchCriteria("type:pdf 待同步").matches(file))
        let portable = SearchCriteria("type:pdf days:7 is:downloaded is:kept", now: now)
        #expect(portable.terms.isEmpty && portable.matches(file))
        #expect(!SearchCriteria("days:1", now: now).matches(file))
        #expect(!SearchCriteria("is:pending").matches(file))
        #expect(SearchCriteria("days:0 days:3651").terms == ["days:0", "days:3651"])
        let index = SearchIndex()
        let result = try await index.filtered([file,hit("MochiMount-Recovery-abc")], query:"bysj type:pdf",kind:5,order:1)
        #expect(result == [file])
    }

    @Test func smartPolicyOptInAndLegacyDecoding() throws {
        let old = try JSONDecoder().decode(FinderCachePolicy.self, from: Data(#"{"limitGiB":0,"exclusions":{}}"#.utf8))
        #expect(old.valid && old.smart == nil)
        let rules = SmartCacheRules()
        #expect(rules.hours(name: "file.MP4", fallback: 24, frequent: false) == 6)
        #expect(rules.hours(name: "file.7z", fallback: 24, frequent: false) == 12)
        #expect(rules.hours(name: "file.PDF", fallback: 24, frequent: false) == 168)
        #expect(rules.hours(name: "file.MOV", fallback: 24, frequent: true) == 168)
        #expect(rules.hours(name: "file.xyz", fallback: 720, frequent: true) == 720)
        #expect(!FinderCachePolicy(smart: .init(movies: -1)).valid)
    }

    @Test func smartEvictionRespectsTypeAccessPinAndPolicyChanges() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let start = Date().addingTimeInterval(10)
        let movie = NSFileProviderItemIdentifier(UUID().uuidString)
        let document = NSFileProviderItemIdentifier(UUID().uuidString)
        let frequent = NSFileProviderItemIdentifier(UUID().uuidString)
        let pinned = NSFileProviderItemIdentifier(UUID().uuidString)
        let urls = [movie: "movie.mov", document: "book.pdf", frequent: "often.mov", pinned: "kept.mov"]
            .mapValues { base.appendingPathComponent($0) }
        let before = NativeRetentionStore(account: "test", base: base, clock: { start })
        _ = try before.updateStoragePolicy { $0.smart = SmartCacheRules() }
        for (id, url) in urls {
            try Data("sample".utf8).write(to: url)
            before.recordAccess(id)
        }
        try before.set(pinned, pinned: true)
        for offset in [1800,3600] {
            NativeRetentionStore(account: "test", base: base, clock: { start.addingTimeInterval(Double(offset)) }).recordAccess(frequent)
        }
        let now = start.addingTimeInterval(8 * 3600)
        let store = NativeRetentionStore(account: "test", base: base, clock: { now })
        var released: [NSFileProviderItemIdentifier] = []
        func prune(change: Bool) async {
            await store.prune(before: now.addingTimeInterval(-24 * 3600), maxAgeHours: 24,
                ancestors: { [$0, .rootContainer] },
                visibleURL: { id in
                    if change { _ = try store.updateStoragePolicy { $0.smart = nil } }
                    return urls[id]!
                }, evict: { released.append($0) }, download: { _ in })
        }
        await prune(change: true)
        #expect(released.isEmpty)
        _ = try store.updateStoragePolicy { $0.smart = SmartCacheRules() }
        await prune(change: false)
        #expect(released == [movie])
    }

    @Test func frequentObservationCountsWindowsAndPreservesPins() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let item = NSFileProviderItemIdentifier(UUID().uuidString)
        for offset in [0, 10, 1800, 7200] {
            let state = NativeRetentionStore(account: "synthetic", base: base, clock: { Date(timeIntervalSince1970: Double(offset)) })
            state.recordAccess(item)
        }
        let store = NativeRetentionStore(account: "synthetic", base: base, clock: { Date(timeIntervalSince1970: 7250) })
        #expect(try store.recentUsage(item).count == 3)
        try store.set(item, pinned: true)
        store.recordAccess(item)
        #expect(!store.allowsRelease([item]))
        let after = NativeRetentionStore(account: "synthetic", base: base, clock: { Date(timeIntervalSince1970: 8 * 86400) })
        #expect(try after.recentUsage(item).count == 0)
        #expect(after.isPinned(item))
    }
}
