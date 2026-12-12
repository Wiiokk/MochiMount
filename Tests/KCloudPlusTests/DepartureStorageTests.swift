import Darwin
import FileProvider
import Foundation
import Testing
@testable import KCloudPlus

struct DepartureStorageTests {
    private let now = Date(timeIntervalSince1970: 1_780_000_000)
    private func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func pendingUploadsAndConflictsKeepBothCopies() throws {
        let log = Data("""
            [
              {"direction":"upload","itemID":"failed","state":"failed"},
              {"itemID":"original","conflictItemID":"sibling","state":"succeeded"},
              {"direction":"upload","itemID":"active","state":"running"},
              {"itemID":"ok","state":"succeeded"},
              {"itemID":"fixed","state":"failed","resolvedBy":"3409A295-1C6C-453F-88B8-E57BF951310E"},
              {"direction":"download","itemID":"fetch","state":"failed"}
            ]
            """.utf8)
        #expect(try CacheUploadGuard.protectedIDs(log) == Set(["failed", "original", "sibling", "active"]))
        #expect(throws: (any Error).self) { try CacheUploadGuard.protectedIDs(Data("malformed".utf8)) }
    }

    @Test func cacheRulesArePerDomainAndUnreadablePoliciesBlockAutomaticEviction() throws {
        let base = try temporary()
        defer { try? FileManager.default.removeItem(at: base) }
        let store = NativeRetentionStore(account: "first", base: base)
        let sibling = NativeRetentionStore(account: "second", base: base)
        let folder = NSFileProviderItemIdentifier(UUID().uuidString)
        let file = NSFileProviderItemIdentifier(UUID().uuidString)
        let chain = [file, folder, .rootContainer]
        #expect(store.allowsRelease(chain))
        let rules = try store.updateStoragePolicy {
            $0.limitGiB = 50
            $0.exclusions[folder.rawValue] = "课程/资料"
        }
        let amount = try #require(rules.budget)
        #expect(amount == 53_687_091_200)
        #expect(try NativeRetentionStore(account: "first", base: base).storagePolicy() == rules)
        #expect(!store.allowsRelease(chain))
        #expect(store.allowsRelease(chain, automatic: false))
        #expect(sibling.allowsRelease(chain))
        #expect(throws: (any Error).self) { try store.updateStoragePolicy { $0.limitGiB = -3 } }
        #expect(try store.storagePolicy() == rules)
        try store.set(file, pinned: true, name: "test", isDirectory: false)
        #expect(!store.allowsRelease(chain, automatic: false))
        #expect(try store.readinessPins(includeFiles: true).map(\.identifier) == [file.rawValue])
        #expect(try store.readinessPins().isEmpty)
        try store.set(file, pinned: false)
        let files = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
        let ruleFile = try #require(files.first { $0.lastPathComponent == "storage.policy" })
        try Data("corrupt".utf8).write(to: ruleFile)
        #expect(!store.allowsRelease([file, .rootContainer]))
        #expect(throws: (any Error).self) { try store.storagePolicy() }
    }

    @Test func accessCannotOverwriteDamagedPinMetadata() throws {
        let base = try temporary()
        defer { try? FileManager.default.removeItem(at: base) }
        let store = NativeRetentionStore(account: "x", base: base)
        let id = NSFileProviderItemIdentifier(UUID().uuidString)
        try store.set(id, pinned: true)
        let files = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
        let record = try #require(files.first { $0.pathExtension == "json" })
        let damaged = Data("truncated".utf8)
        try damaged.write(to: record)
        store.recordAccess(id)
        #expect(!store.allowsRelease([id], automatic: false))
        #expect(!store.allowsRelease([id]))
        #expect(throws: (any Error).self) { try store.set(id, pinned: false) }
        #expect(try Data(contentsOf: record) == damaged)
    }

    @Test func pressureExclusionIsCheckedAgainAfterURLResolution() async throws {
        let base = try temporary()
        defer { try? FileManager.default.removeItem(at: base) }
        let url = base.appendingPathComponent("data")
        try Data(repeating: 1, count: 10).write(to: url)
        let store = NativeRetentionStore(account: "x", base: base)
        let parent = NSFileProviderItemIdentifier(UUID().uuidString)
        let child = NSFileProviderItemIdentifier(UUID().uuidString)
        var info = stat()
        #expect(lstat(url.path, &info) == 0)
        var attempts = 0
        try await store.relievePressure([store.pressureFile(child, info: info)], threshold: 1,
                                       available: { 0 }, ancestors: { [$0, parent, .rootContainer] },
                                       visibleURL: { _ in
            _ = try store.updateStoragePolicy { $0.exclusions[parent.rawValue] = "data" }
            return url
        }, evict: { _ in attempts += 1 })
        #expect(attempts == 0)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test func cacheRowRefusesChangedSymlinkAndHardLinkedCopies() throws {
        let base = try temporary()
        defer { try? FileManager.default.removeItem(at: base) }
        let path = base.appendingPathComponent("file")
        try Data("12345".utf8).write(to: path)
        var info = stat()
        #expect(lstat(path.path, &info) == 0)
        let row = CacheResident(id: "id", path: ["file"], parents: [], bytes: 4096, logical: 5,
                                accessed: now, state: .candidate, reason: nil, token: CacheResident.stamp(info))
        #expect(row.matches(info))
        var dataless = info
        dataless.st_flags |= UInt32(SF_DATALESS)
        #expect(!row.matches(dataless))
        let link = base.appendingPathComponent("link")
        #expect(symlink(path.path, link.path) == 0)
        #expect(lstat(link.path, &info) == 0 && !row.matches(info))
        #expect(Darwin.link(path.path, base.appendingPathComponent("second").path) == 0)
        #expect(lstat(path.path, &info) == 0 && !row.matches(info))
        try Data("54321".utf8).write(to: path, options: .atomic)
        #expect(lstat(path.path, &info) == 0 && !row.matches(info))
    }

    @Test func directoryRankAndDuplicateGroupsRespectIdleFilterAndProtection() {
        func row(_ id: String, _ path: [String], _ bytes: Int64, _ old: Int, _ state: CacheResident.State = .candidate) -> CacheResident {
            .init(id: id, path: path, parents: [], bytes: bytes, logical: 10,
                  accessed: now.addingTimeInterval(-Double(old) * 86_400), state: state, reason: nil, token: Data())
        }
        let rows = [row("1", ["B", "file"], 100, 7), row("2", ["A", "sub", "file"], 85, 11),
                    row("3", ["A", "another"], 40, 30, .protected), row("4", ["root"], 200, 2)]
        let recent = CacheResident.ranked(rows, idleDays: 7, now: now)
        #expect(recent.map(\.id) == ["1", "2", "3"])
        #expect(CacheResident.folders(rows, at: []).map(\.bytes) == [125, 100])
        #expect(CacheResident.folders(rows, at: ["A"]).first?.name == "sub")
        #expect(Set(CacheResident.potentialMatches(recent).map(\.id)) == ["1", "2"])
    }

    @Test func localInventoryPersistsOnlyCompleteRelativeTreesPerDomain() throws {
        let base = try temporary()
        defer { try? FileManager.default.removeItem(at: base) }
        let first = OfflineInventory.Store(account: "first", base: base)
        let second = OfflineInventory.Store(account: "second", base: base)
        let root = OfflineInventory.Entry(id: "r", relative: "", directory: true)
        let value = OfflineInventory(root: "r", checkedAt: now, items: [root, .init(id: "x", relative: "文件夹/文件", directory: false, size: 4)])
        try first.save(value)
        #expect(try first.load("r") == value)
        #expect(throws: (any Error).self) { try second.load("r") }
        for invalid in ["", "../outside", "abc//file", "/absolute", "dir/./sample"] {
            let bad = OfflineInventory(root: "r", checkedAt: now, items: [root, .init(id: nil, relative: invalid, directory: false)])
            #expect(throws: (any Error).self) { try first.save(bad) }
            #expect(try first.load("r") == value)
        }
        try first.purgeUnpinned(keeping: [])
        #expect(throws: (any Error).self) { try first.load("r") }
    }

    @Test func fillMoreThan256SkipsDuplicatesUnknownAndInFlightItems() {
        var folder = FinderOfflineFolder(id: "folder", name: "材料", finished: true)
        for n in 0..<600 {
            folder.file(bytes: 1, available: false)
            folder.detail(id: "file\(n)", targetsParent: n == 599, path: "\(n)", message: "", retry: n != 2, problem: false)
        }
        var single = FinderOfflineFolder(id: "file1", name: "已选", singleFile: true, finished: true)
        single.file(bytes: 1, available: false)
        single.detail(id: "file1", path: "已选", message: "", retry: true, problem: false)
        let queue = OfflineQueue([folder, single])
        #expect(queue.count == 598 && queue.batches.count == 19)
        #expect(queue.batches.allSatisfy { $0.targets.count <= 32 })
        #expect(!queue.batches.flatMap(\.targets).contains("file599"))
        #expect(!queue.batches.flatMap(\.targets).contains("file2"))
        #expect(queue.batches.flatMap(\.targets).filter { $0 == "file1" }.count == 1)
    }
}
