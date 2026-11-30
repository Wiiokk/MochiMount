import Darwin
import FileProvider
import Foundation
import Testing
@testable import KCloudPlus

struct CacheDiskUsageTests {
    private func temporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func inspect(_ file: URL) throws -> stat {
        var data = stat()
        guard lstat(file.path, &data) == 0 else { throw POSIXError(.ENOENT) }
        return data
    }

    @Test func sparseFilesUsePhysicalBlocksAndHardlinksCountOnce() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("sparse")
        let same = dir.appendingPathComponent("second-link")
        let fd = open(source.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        defer { close(fd) }
        var byte: UInt8 = 1
        #expect(pwrite(fd, &byte, 1, 64 * 1024 * 1024) == 1 && fsync(fd) == 0)
        #expect(link(source.path, same.path) == 0)
        let stat = try inspect(source), blocks = Int64(stat.st_blocks) * 512
        #expect(blocks > 0 && blocks < stat.st_size)
        var tally = CacheAllocation()
        tally.add(stat, as: .reclaimable)
        tally.add(try inspect(same), as: .protected)
        #expect(tally.usage(available: nil) == CacheDiskUsage(protectedBytes: blocks))
        #expect(CacheDiskPressure.available(at: dir.appendingPathComponent("not-created")) != nil)
        #expect(CacheDiskPressure.bytes(0) == 0 && CacheDiskPressure.bytes(13) == 0)
    }

    @Test func applicationPressureProtectsPinnedEditedAndOpenFiles() async throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let cache = LocalFileCache(root: base.appendingPathComponent("cache"), availableSpace: { _ in 0 })
        let endpoint = URL(string: "https://offline.invalid/dav/")!
        let c = DAVAccessCredentials(endpoint: endpoint, username: "fixture", password: "", connectionID: "local")
        func file(_ name: String, bytes: Int) async throws -> (DAVEntry, URL) {
            let source = base.appendingPathComponent(name)
            try Data(repeating: 42, count: bytes).write(to: source)
            let entry = DAVEntry(url: endpoint.appendingPathComponent(name), name: name, isDirectory: false,
                                 size: Int64(bytes), createdAt: nil, modifiedAt: nil, etag: "\"v1\"")
            _ = try await cache.adoptDownload(entry, credentials: c, file: source, receivedAt: Date())
            return try await (entry, #require(cache.status(entry, credentials: c)?.url))
        }
        let pinned = try await file("pinned", bytes: 13500)
        let openFile = try await file("in-use", bytes: 25000).1
        let clean = try await file("clean", bytes: 33500).1
        let edited = try await file("edited", bytes: 15000).1
        try await cache.setPinned(true, entry: pinned.0, credentials: c)
        #expect(chmod(edited.path, 0o600) == 0)
        try Data([1, 2, 3]).write(to: edited)
        let usage = try await cache.diskUsage(credentials: c)
        let held = Int64(try inspect(pinned.1).st_blocks) * 512
        let reclaimable = Int64(try inspect(openFile).st_blocks + inspect(clean).st_blocks) * 512
        let protected = Int64(try inspect(edited).st_blocks) * 512
        #expect(usage.heldBytes == held)
        #expect(usage.reclaimableBytes == reclaimable)
        #expect(usage.protectedBytes == protected)
        #expect(usage.availableBytes == 0 && !usage.isPartial)
        try await cache.prune()
        #expect(FileManager.default.fileExists(atPath: clean.path))
        let handle = try FileHandle(forReadingFrom: openFile)
        try await cache.prune(reserveGiB: 2)
        #expect(!FileManager.default.fileExists(atPath: clean.path))
        #expect(FileManager.default.fileExists(atPath: openFile.path))
        #expect(FileManager.default.fileExists(atPath: pinned.1.path) && FileManager.default.fileExists(atPath: edited.path))
        try handle.close()
        try await cache.prune(reserveGiB: 2)
        #expect(!FileManager.default.fileExists(atPath: openFile.path))
    }

    @Test func recentUploadReleaseTouchesOnlyEligiblePrivateCopies() async throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let cache = LocalFileCache(root: base.appendingPathComponent("cache"))
        let endpoint = URL(string: "https://offline.invalid/dav")!
        let c = DAVAccessCredentials(endpoint: endpoint, username: "fixture", password: "", connectionID: "recent")
        let file = base.appendingPathComponent("original.bin")
        let bytes = Data(repeating: 77, count: 12_000)
        try bytes.write(to: file)
        let entry = DAVEntry(url: endpoint.appendingPathComponent("upload.bin"), name: "upload.bin", isDirectory: false,
                             size: Int64(bytes.count), createdAt: nil, modifiedAt: nil, etag: "\"version\"")
        _ = try await cache.adoptDownload(entry, credentials: c, file: file, receivedAt: Date())
        let id = UUID()
        func remove(_ release: Bool) async throws -> UploadCopyResult.State {
            try await cache.recentUploadCopy(id: id, remote: entry.url, account: c.connectionID, endpoint: endpoint,
                                             username: c.username, evict: release).state
        }
        #expect(try await remove(false) == .available)
        try await cache.setPinned(true, entry: entry, credentials: c)
        #expect(try await remove(true) == .retained)
        try await cache.setPinned(false, entry: entry, credentials: c)
        #expect(try await remove(true) == .released)
        #expect(try await remove(true) == .cloudOnly)
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test func finderPressureRevalidatesPinsAndAccessAndStopsAtTarget() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let since = Date(timeIntervalSince1970: 1_500_000_000)
        let store = NativeRetentionStore(account: "fixture", base: root, clock: { since })
        let parent = NSFileProviderItemIdentifier("parent")
        let names = ["ancestor-pinned", "open", "old", "new"]
        var candidates: [NativeRetentionStore.PressureFile] = []
        for (rank, name) in names.enumerated() {
            let file = root.appendingPathComponent(name)
            try Data(repeating: 7, count: 4096).write(to: file)
            let time = Int(since.timeIntervalSince1970) + rank
            var times = [timespec(tv_sec: time, tv_nsec: 0), timespec(tv_sec: time, tv_nsec: 0)]
            #expect(utimensat(AT_FDCWD, file.path, &times, 0) == 0)
            candidates.append(store.pressureFile(.init(name), info: try inspect(file)))
        }
        try store.set(parent, pinned: true)
        var attempted: [String] = []
        var free: Int64 = 0
        try await store.relievePressure(candidates.reversed(), threshold: 100, available: { free },
            ancestors: { $0.rawValue == "ancestor-pinned" ? [$0, parent, .rootContainer] : [$0, .rootContainer] },
            visibleURL: { root.appendingPathComponent($0.rawValue) },
            evict: {
                attempted.append($0.rawValue)
                if $0.rawValue == "open" { throw POSIXError(.EBUSY) }
                free = 100
            })
        #expect(attempted == ["open", "old"])
        try await store.relievePressure(candidates, threshold: 100, available: { nil }, ancestors: { [$0] },
                                       visibleURL: { _ in throw POSIXError(.EIO) }, evict: { _ in Issue.record("Unknown free space triggered eviction") })
    }
}
