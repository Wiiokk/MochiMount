import Foundation
import Testing
@testable import KCloudPlus

struct ManagedUploadTests {
    @Test func preservesConcurrentFileAndCleansStagingAfterSizeMismatch() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/upload_server.py")
        let server = Process()
        let output = Pipe()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = [fixture.path]
        server.standardOutput = output
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        let startup = output.fileHandleForReading.availableData
        let port = try #require(Int(String(decoding: startup, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        let base = try #require(URL(string: "http://127.0.0.1:\(port)"))
        let input = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: input) }
        let data = Data(repeating: 0x45, count: 210_011)
        try data.write(to: input)
        func upload(_ scope: String) async throws {
            let endpoint = base.appendingPathComponent(scope)
            let credentials = DAVAccessCredentials(endpoint: endpoint, username: "fixture", password: "fixture", connectionID: "fixture")
            try await ManagedUpload.send(file: input, name: "file", directory: endpoint, credentials: credentials) { _, _ in }
        }

        try await upload("normal")
        let normal = try await URLSession.shared.data(from: base.appendingPathComponent("normal/file")).0
        #expect(normal == data)
        await #expect(throws: DAVFileError.exists) { try await upload("normal") }
        await #expect(throws: DAVFileError.exists) { try await upload("race") }
        let racing = try await URLSession.shared.data(from: base.appendingPathComponent("race/file")).0
        #expect(racing == Data("concurrent writer".utf8))
        await #expect(throws: ManagedUploadError.self) { try await upload("bad-size") }
        do {
            try await upload("put-timeout")
            Issue.record("Expected a staged gateway timeout")
        } catch ManagedUploadError.stage(let phase, let detail) {
            #expect(phase == "发送文件数据" && detail.contains("HTTP 504") && detail.contains("刷新"))
        }
        try await upload("lag-delete")
        let lag = base.appendingPathComponent("lag-delete")
        let credentials = DAVAccessCredentials(endpoint: lag, username: "fixture", password: "fixture", connectionID: "fixture")
        let file = try #require(try await DAVFiles.metadata(at: lag.appendingPathComponent("file"), credentials: credentials))
        try await DAVFiles.delete(endpoint: lag, username: credentials.username, password: credentials.password, entry: file)
        let deleteCount = try await URLSession.shared.data(from: base.appendingPathComponent("delete-count")).0
        #expect(deleteCount == Data("1".utf8))
        let remaining = try await URLSession.shared.data(from: base.appendingPathComponent("stage-count")).0
        #expect(remaining == Data("0".utf8))
    }
}
