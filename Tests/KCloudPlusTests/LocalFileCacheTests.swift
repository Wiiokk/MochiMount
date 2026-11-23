import CryptoKit
import Foundation
import Testing
@testable import KCloudPlus

private final class CacheTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date()
    func now() -> Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value.addTimeInterval(seconds) } }
}

private actor DownloadStarts {
    var count = 0
    func record() { count += 1 }
}

private struct CacheDAVServer {
    let process: Process
    let origin: URL
    var root: URL { origin.appendingPathComponent("dav") }
    var credentials: DAVAccessCredentials { DAVAccessCredentials(endpoint: root, username: "fixture", password: "fixture", connectionID: "scope-a") }

    init() throws {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/cache_server.py")
        let server = Process(), output = Pipe()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = [script.path]
        server.standardOutput = output
        try server.run()
        let data = output.fileHandleForReading.availableData
        let port = try #require(Int(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        process = server
        origin = try #require(URL(string: "http://127.0.0.1:\(port)"))
    }

    func stop() { if process.isRunning { process.terminate(); process.waitUntilExit() } }

    func entry(_ name: String = "sample") -> DAVEntry {
        DAVEntry(url: root.appendingPathComponent(name), name: name, isDirectory: false, size: 1024 * 1024,
                 createdAt: nil, modifiedAt: nil, etag: nil)
    }

    func change(_ action: String) async throws {
        var r = URLRequest(url: origin.appendingPathComponent(action))
        r.httpMethod = "POST"
        _ = try await URLSession.shared.data(for: r)
    }

    func getCount() async throws -> Int? {
        let data = try await URLSession.shared.data(from: origin.appendingPathComponent("gets")).0
        return Int(String(decoding: data, as: UTF8.self))
    }
}

struct LocalFileCacheTests {
    @Test func reopensVerifiedBytesAcrossInstancesAndProtectsEditedFiles() async throws {
        let server = try CacheDAVServer()
        defer { server.stop() }
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storage) }
        let cache = LocalFileCache(root: storage), second = LocalFileCache(root: storage)
        let entry = server.entry(), credentials = server.credentials
        let starts = DownloadStarts()
        async let a = cache.obtain(entry, credentials: credentials, willDownload: { _ in await starts.record() })
        async let b = second.obtain(entry, credentials: credentials, willDownload: { _ in await starts.record() })
        let (first, copy) = try await (a, b)
        #expect(await starts.count == 1)
        #expect(first == copy)
        #expect(try await server.getCount() == 1)
        #expect(try Data(contentsOf: copy) == Data(repeating: 1, count: 1024 * 1024))
        #expect(try await cache.entry(forLocalFile: copy, credentials: credentials)?.url == entry.url)
        #expect(try await cache.entry(forRemoteURL: entry.url, credentials: credentials)?.url == entry.url)
        let other = DAVAccessCredentials(endpoint: server.root, username: "fixture", password: "fixture", connectionID: "another-scope")
        #expect(try await cache.stored(credentials: other).isEmpty)
        #expect(try await cache.entry(forLocalFile: copy, credentials: other) == nil)
        try await server.change("change")
        let updated = try await cache.obtain(entry, credentials: credentials)
        #expect(updated != copy)
        #expect(try Data(contentsOf: updated) == Data(repeating: 2, count: 1024 * 1024))
        let edited = Data("local edit".utf8)
        try edited.write(to: updated, options: .atomic)
        await #expect(throws: FileCacheError.locallyEdited) { try await cache.evict(entry, credentials: credentials) }
        await #expect(throws: FileCacheError.locallyEdited) { _ = try await cache.obtain(entry, credentials: credentials) }
        #expect(try Data(contentsOf: updated) == edited)
    }

    @Test func offlinePinsAndExpirationSurviveRestart() async throws {
        let server = try CacheDAVServer(), testClock = CacheTestClock()
        defer { server.stop() }
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storage) }
        let cache = LocalFileCache(root: storage, clock: { testClock.now() })
        let entry = server.entry(), credentials = server.credentials
        let url = try await cache.obtain(entry, credentials: credentials, pin: true)
        let restored = LocalFileCache(root: storage, clock: { testClock.now() })
        #expect(try await restored.stored(credentials: credentials).first?.isPinned == true)
        server.stop()
        testClock.advance(48 * 3600)
        try await restored.prune()
        #expect(try await restored.openCached(entry, credentials: credentials) == url)
        #expect(try await restored.obtain(entry, credentials: credentials) == url)
        try await restored.setPinned(false, entry: entry, credentials: credentials)
        testClock.advance(23 * 3600)
        try await restored.prune()
        #expect(try await restored.stored(credentials: credentials).count == 1)
        testClock.advance(2 * 3600)
        try await restored.prune()
        #expect(try await restored.stored(credentials: credentials).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func cancellationUnexpectedSizeAndRedirectNeverPublishPartialFiles() async throws {
        let server = try CacheDAVServer()
        defer { server.stop() }
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storage) }
        let cache = LocalFileCache(root: storage), credentials = server.credentials
        let job = Task { try await cache.obtain(server.entry("slow"), credentials: credentials) }
        try await Task.sleep(for: .milliseconds(220))
        job.cancel()
        await #expect(throws: CancellationError.self) { _ = try await job.value }
        #expect(try await cache.stored(credentials: credentials).isEmpty)
        await #expect(throws: DAVProbeError.redirect) { _ = try await cache.obtain(server.entry("escaped"), credentials: credentials) }
        try await server.change("break-length")
        await #expect(throws: FileCacheError.wrongLength) { _ = try await cache.obtain(server.entry(), credentials: credentials) }
        #expect(try await cache.stored(credentials: credentials).isEmpty)
    }

    @Test func importsFinderBytesOnceWithoutReplacingPinnedOrEditedCopies() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let cache = LocalFileCache(root: temp.appendingPathComponent("cache"))
        let root = URL(string: "https://example.test/dav")!
        let c = DAVAccessCredentials(endpoint: root, username: "fixture", password: "", connectionID: "x")
        let file = temp.appendingPathComponent("spool")
        try Data("abcd".utf8).write(to: file)
        let entry = DAVEntry(url: root.appendingPathComponent("file"), name: "file", isDirectory: false, size: 4,
                             createdAt: nil, modifiedAt: nil, etag: "\"v1\"")
        let received = Date()
        await #expect(throws: FileCacheError.wrongLength) {
            _ = try await cache.adoptDownload(entry, credentials: c, file: file, receivedAt: received, expectedSHA256: "ffff")
        }
        #expect(try await cache.adoptDownload(entry, credentials: c, file: file, receivedAt: received))
        try await cache.setPinned(true, entry: entry, credentials: c)
        let second = DAVEntry(url: entry.url, name: entry.name, isDirectory: false, size: 4, createdAt: nil, modifiedAt: nil, etag: "\"v2\"")
        #expect(try await !cache.adoptDownload(second, credentials: c, file: file, receivedAt: Date()))
        let local = try await cache.openCached(entry, credentials: c)
        try Data("edit".utf8).write(to: local, options: .atomic)
        try await cache.setPinned(false, entry: entry, credentials: c)
        #expect(try await !cache.adoptDownload(second, credentials: c, file: file, receivedAt: Date()))
        #expect(try Data(contentsOf: local) == Data("edit".utf8))
        #expect(FileManager.default.fileExists(atPath: file.path))
    }
}
