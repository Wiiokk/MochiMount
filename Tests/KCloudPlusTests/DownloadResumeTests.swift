import Foundation
import Testing
@testable import KCloudPlus

struct DownloadResumeTests {
    @Test(arguments: ["resume", "resume-ignore", "resume-wrong-start", "resume-corrupt", "resume-replaced", "resume-cancelled", "resume-bad-full"])
    func persistedPrefixAndConditionalFallback(resource: String) async throws {
        let server = try CacheDAVServer()
        defer { server.stop() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = server.entry(resource), transfer = UUID()
        let first = LocalFileCache(root: root)
        let task = Task { try await first.obtain(entry, credentials: server.credentials, transferID: transfer) }
        var checkpoint: URL?
        let limit = ContinuousClock.now.advanced(by: .seconds(5))
        while checkpoint == nil && ContinuousClock.now < limit {
            let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey])
            checkpoint = files?.compactMap { $0 as? URL }.first {
                $0.pathExtension == "part" && ((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) >= 65536
            }
            if checkpoint == nil { try await Task.sleep(for: .milliseconds(8)) }
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        let saved = try #require(checkpoint)
        let bytes = try #require(saved.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        #expect(bytes > 0 && bytes < 1024 * 1024)
        #expect(try await first.stored(credentials: server.credentials).isEmpty)
        if resource == "resume-replaced" { try await server.change("change") }
        if resource == "resume-cancelled" {
            let c = server.credentials
            try await first.discardPartial(transfer, url: entry.url, account: "another-account", endpoint: c.endpoint, username: c.username)
            #expect(FileManager.default.fileExists(atPath: saved.path))
            try await first.discardPartial(transfer, url: entry.url, account: c.connectionID, endpoint: c.endpoint, username: c.username)
            #expect(!FileManager.default.fileExists(atPath: saved.path))
        }
        let afterRestart = LocalFileCache(root: root)
        if resource == "resume-bad-full" {
            await #expect(throws: FileCacheError.remoteChanged) {
                _ = try await afterRestart.obtain(entry, credentials: server.credentials, transferID: transfer)
            }
            #expect(try await afterRestart.stored(credentials: server.credentials).isEmpty)
            return
        }
        let result = try await afterRestart.obtain(entry, credentials: server.credentials, transferID: transfer)
        let expected: UInt8 = resource == "resume-replaced" ? 2 : 1
        #expect(try Data(contentsOf: result) == Data(repeating: expected, count: 1024 * 1024))
        let trace = try await URLSession.shared.data(from: server.origin.appendingPathComponent("ranges")).0
        let requests = String(decoding: trace, as: UTF8.self).split(separator: ",").compactMap { Int($0) }
        switch resource {
        case "resume-replaced", "resume-cancelled": #expect(requests == [0, 0])
        case "resume-corrupt", "resume-wrong-start": #expect(requests == [0, bytes, 0])
        default: #expect(requests == [0, bytes])
        }
        #expect(!FileManager.default.fileExists(atPath: saved.path))
        #expect(!FileManager.default.fileExists(atPath: saved.deletingPathExtension().appendingPathExtension("json").path))
    }
}
