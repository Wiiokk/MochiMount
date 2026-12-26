import Foundation
import Testing
@testable import KCloudPlus

private actor UploadChecks {
    var checkpoint: InterruptedUpload?
    func record(_ value: InterruptedUpload) { checkpoint = value }
}

struct ManagedUploadTests {
    @Test func withdrawnSourceIsDistinctFromServerErrors() async throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let endpoint = URL(string: "https://example.test/dav")!
        let c = DAVAccessCredentials(endpoint: endpoint, username: "test", password: "test", connectionID: "test")
        do {
            _ = try await ManagedUpload.send(file: missing, name: "document.txt", directory: endpoint, credentials: c) { _, _ in }
            Issue.record("A removed source must stop before reaching DAV")
        } catch ManagedUploadError.sourceRemoved { }
        #expect(!ManagedUpload.missingLocalFile(DAVProbeError.http(404)))
        #expect(!ManagedUpload.missingLocalFile(POSIXError(.EACCES)))
    }

    @Test func cloudRecheckDistinguishesVerifiedMetadataFromMissingAndChangedContent() throws {
        let url = URL(string: "https://example.test/dav/document.txt")!
        let original = DAVEntry(url: url, name: "document.txt", isDirectory: false, size: 4, createdAt: nil, modifiedAt: nil, etag: "\"verified\"")
        let proof = try #require(UploadConfirmation(original))
        func result(_ size: Int64?, _ etag: String?) -> UploadCloudCheck.Result {
            let entry = DAVEntry(url: url, name: original.name, isDirectory: false, size: size, createdAt: nil, modifiedAt: nil, etag: etag)
            return UploadCloudCheck.compare(entry, expectedBytes: proof.bytes, initial: proof).result
        }
        #expect(result(4, "W/\"verified\"") == .matched)
        #expect(result(4, "\"different\"") == .changed)
        #expect(result(5, "\"verified\"") == .changed)
        #expect(result(4, nil) == .sizeOnly)
        #expect(result(nil, nil) == .unavailable)
        #expect(UploadCloudCheck.compare(nil, expectedBytes: proof.bytes, initial: proof).result == .missing)
    }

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
        @discardableResult func upload(_ scope: String) async throws -> DAVEntry {
            let endpoint = base.appendingPathComponent(scope)
            let credentials = DAVAccessCredentials(endpoint: endpoint, username: "fixture", password: "fixture", connectionID: "fixture")
            return try await ManagedUpload.send(file: input, name: "file", directory: endpoint, credentials: credentials) { _, _ in }
        }

        // A fresh GET detects same-size replacements even on servers with an unchanged opaque ETag.
        let opaque = try await upload("stable-tag")
        let stable = DAVAccessCredentials(endpoint: opaque.url.deletingLastPathComponent(), username: "fixture",
                                          password: "fixture", connectionID: "fixture")
        let source = try await ManagedUpload.fingerprint(input)
        #expect(try await ManagedUpload.readback(opaque, credentials: stable) == source)
        var overwrite = URLRequest(url: opaque.url)
        overwrite.httpMethod = "PUT"
        overwrite.httpBody = Data(repeating: 0x71, count: data.count)
        _ = try await URLSession.shared.data(for: overwrite)
        let differentBytes = try await ManagedUpload.readback(opaque, credentials: stable)
        #expect(differentBytes.bytes == source.bytes && differentBytes.sha256 != source.sha256)
        let raced = try await upload("changes-during-get")
        let unstable = DAVAccessCredentials(endpoint: raced.url.deletingLastPathComponent(), username: "fixture",
                                            password: "fixture", connectionID: "fixture")
        await #expect(throws: DAVFileError.stale) { try await ManagedUpload.readback(raced, credentials: unstable) }

        let recoveredPUT = try await upload("incomplete-put")
        #expect(recoveredPUT.size == Int64(data.count))
        let delayed = try await upload("late-size")
        #expect(delayed.size == Int64(data.count))
        #expect(!ManagedUpload.retryableStagingFailure(.stage("提交云端文件名", .http(400))))
        #expect(!ManagedUpload.retryableStagingFailure(.cleanup(DAVProbeError.http(400), "pending")))
        let final = try await upload("normal")
        let confirmation = try #require(UploadConfirmation(final))
        #expect(confirmation.name == "file" && confirmation.bytes == data.count)
        let normal = try await URLSession.shared.data(from: base.appendingPathComponent("normal/file")).0
        #expect(normal == data)
        await #expect(throws: DAVFileError.exists) { try await upload("normal") }
        await #expect(throws: DAVFileError.exists) { try await upload("race") }
        let racing = try await URLSession.shared.data(from: base.appendingPathComponent("race/file")).0
        #expect(racing == Data("concurrent writer".utf8))
        await #expect(throws: ManagedUploadError.self) { try await upload("bad-size") }
        let interruptedEndpoint = base.appendingPathComponent("lost-commit")
        let interruptedCredentials = DAVAccessCredentials(endpoint: interruptedEndpoint, username: "fixture",
                                                          password: "fixture", connectionID: "fixture")
        let log = UploadChecks()
        do {
            _ = try await ManagedUpload.send(file: input, name: "file", directory: interruptedEndpoint,
                                             credentials: interruptedCredentials, checkpoint: { await log.record($0) }) { _, _ in }
            Issue.record("Expected the server to lose the MOVE response")
        } catch {
            #expect(ManagedUpload.canRecover(error))
        }
        let saved = await log.checkpoint
        let journal = try #require(saved?.fingerprint == nil ? nil : saved)
        let reopened = try JSONDecoder().decode(InterruptedUpload.self, from: JSONEncoder().encode(journal))
        let recovered = try await ManagedUpload.recover(reopened, at: reopened.target, credentials: interruptedCredentials)
        #expect(recovered?.size == Int64(data.count))

        var replace = URLRequest(url: reopened.target)
        replace.httpMethod = "PUT"
        replace.httpBody = Data(repeating: 0x33, count: data.count)
        _ = try await URLSession.shared.data(for: replace)
        await #expect(throws: DAVFileError.exists) {
            try await ManagedUpload.recover(reopened, at: reopened.target, credentials: interruptedCredentials)
        }
        let different = try await URLSession.shared.data(from: reopened.target).0
        #expect(different == replace.httpBody)

        do {
            try await upload("put-timeout")
            Issue.record("Expected a staged gateway timeout")
        } catch ManagedUploadError.stage(let phase, let detail) {
            #expect(phase == "发送文件数据" && detail == .http(504))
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

        let staging = interruptedEndpoint.appendingPathComponent(ManagedUpload.stagingName(for: reopened.attempt))
        var stage = URLRequest(url: staging)
        stage.httpMethod = "PUT"
        stage.httpBody = replace.httpBody
        _ = try await URLSession.shared.data(for: stage)
        try await ManagedUpload.discardStaging(reopened, credentials: interruptedCredentials)
        let replacement = try await URLSession.shared.data(from: staging).0
        #expect(replacement == stage.httpBody)

        stage.httpBody = data
        _ = try await URLSession.shared.data(for: stage)
        var oldJournal = reopened
        oldJournal.stagingETag = nil
        try await ManagedUpload.discardStaging(oldJournal, credentials: interruptedCredentials)
        let unowned = try await DAVFiles.metadata(at: staging, credentials: interruptedCredentials)
        #expect(unowned != nil)
        try await ManagedUpload.discardStaging(reopened, credentials: interruptedCredentials)
        let cleaned = try await DAVFiles.metadata(at: staging, credentials: interruptedCredentials)
        #expect(cleaned == nil)
    }
}


private actor SlotProbe {
    private var active = 0
    private(set) var peak = 0
    func run() async throws {
        active += 1
        peak = max(active, peak)
        defer { active -= 1 }
        try await Task.sleep(for: .milliseconds(60))
    }
}

@Test func uploadBurstBoundsWorkAndCancellationReleasesTheQueue() async throws {
    let slots = UploadSlots(limit: 2)
    let probe = SlotProbe()
    let burst = (0..<16).map { _ in
        Task { try await slots.withSlot { try await probe.run() } }
    }
    try await Task.sleep(for: .milliseconds(15))
    for task in burst.suffix(6) { task.cancel() }
    for task in burst { do { try await task.value } catch is CancellationError { } }
    #expect(await probe.peak <= 2)
    let value = try await slots.withSlot { 42 }
    #expect(value == 42)
}
