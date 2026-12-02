import Foundation
import Testing
@testable import KCloudPlus

struct ConflictComparisonTests {
    @Test func loadsFreshBytesAndRefusesAChangedVersion() async throws {
        let server = try CacheDAVServer()
        defer { server.stop() }
        let url = server.root.appendingPathComponent("original.txt")
        let first = await ConflictFileInfo.inspect(url, using: server.credentials)
        let expected = try #require(first.entry)
        let snapshot = try await ConflictSnapshot.read(expected, using: server.credentials)
        #expect(try Data(contentsOf: snapshot.file) == Data(repeating: 1, count: 1024 * 1024))
        try await server.change("change")
        await #expect(throws: FileCacheError.remoteChanged) {
            _ = try await ConflictSnapshot.read(expected, using: server.credentials)
        }
        #expect(try await server.getCount() == 1)
        #expect(!ConflictSnapshot.sameRevision(server.entry(), server.entry()))
    }

    @Test func saveUsesExclusiveCommitEvenWhenDestinationAppearsMidCopy() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("采用版本.txt")
        let original = Data("原文件".utf8), selected = Data("选定内容".utf8)
        let snapshot = try ConflictSnapshot(name: "fixture.txt")
        try selected.write(to: snapshot.file)
        await #expect(throws: CloudFailure.self) {
            try await snapshot.saveNewFile(at: destination) { try original.write(to: destination) }
        }
        #expect(try Data(contentsOf: destination) == original)
        let another = directory.appendingPathComponent("新版本.txt")
        try await snapshot.saveNewFile(at: another) {}
        #expect(try Data(contentsOf: another) == selected)
        #expect(try Data(contentsOf: snapshot.file) == selected)
    }

    @Test func refusesContentThatChangedDuringPreviewDownload() async throws {
        let server = try CacheDAVServer()
        defer { server.stop() }
        let url = server.root.appendingPathComponent("slow")
        let info = await ConflictFileInfo.inspect(url, using: server.credentials)
        let file = try #require(info.entry)
        let download = Task { try await ConflictSnapshot.read(file, using: server.credentials) }
        defer { download.cancel() }
        for _ in 0..<100 {
            if try await server.getCount() == 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(await server.getCount() == 1)
        try await server.change("change")
        await #expect(throws: FileCacheError.remoteChanged) { _ = try await download.value }
    }
}
