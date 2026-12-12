import Foundation
import Testing
@testable import KCloudPlus

struct MutationSafetyTests {
    private func withDAV(_ fixture: String, check: (URL) async throws -> Void) async throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/" + fixture)
        let server = Process()
        let output = Pipe()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = [source.path]
        server.standardOutput = output
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        let line = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        try await check(try #require(URL(string: "http://127.0.0.1:\(port)")))
    }

    @Test func nonRecursiveDeleteRequiresEveryListingAndRestoresParkedDirectories() async throws {
        try await withDAV("incomplete_listing.py") { base in
            for (scenario, lists) in [("before", 1), ("baseline", 2), ("parked", 3), ("final", 4),
                                      ("malformed", 1), ("concurrent", 4), ("vanished", 4)] {
                let root = base.appendingPathComponent(scenario)
                let c = DAVAccessCredentials(endpoint: root, username: "fixture", password: "fixture", connectionID: UUID().uuidString)
                let journal = try ProviderRecovery.directory(c)
                defer { try? FileManager.default.removeItem(at: journal) }
                let folder = try await ProviderDAVWrites.require(root.appendingPathComponent("folder"), c)
                do {
                    try await ProviderDAVWrites.delete(folder, recursive: false, c)
                    Issue.record("Unexpected directory deletion for \(scenario)")
                } catch ProviderWriteError.incompleteDirectory where scenario != "concurrent" {
                } catch ProviderWriteError.directoryNotEmpty where scenario == "concurrent" {}
                let summary = try await URLSession.shared.data(from: root).0
                #expect(String(decoding: summary, as: UTF8.self) == "folder \(lists > 2 ? 2 : 0) 0 \(lists)")
            }
        }
    }

    @Test(arguments: [false, true])
    func pausingBeforeDeleteKeepsOriginalEvenAfterParking(_ afterParking: Bool) async throws {
        try await withDAV("incomplete_listing.py") { base in
            let root = base.appendingPathComponent("timeout")
            let c = DAVAccessCredentials(endpoint: root, username: "fixture", password: "fixture", connectionID: UUID().uuidString)
            let journal = try ProviderRecovery.directory(c)
            defer { try? FileManager.default.removeItem(at: journal) }
            let folder = try await ProviderDAVWrites.require(root.appendingPathComponent("folder"), c)
            do {
                try await ProviderDAVWrites.delete(folder, recursive: false, c, beforeCommit: {
                    let parked = try ProviderRecovery.recordCount(c) > 0
                    if parked == afterParking { throw ProviderWriteError.readOnly }
                })
                Issue.record("Paused delete should never commit")
            } catch ProviderWriteError.readOnly {
                let summary = try await URLSession.shared.data(from: root).0
                #expect(String(decoding: summary, as: UTF8.self) == (afterParking ? "folder 2 0 4" : "folder 0 0 2"))
            }
        }
    }

    @Test func timedOutDeleteIsNeverRetriedOrRestoredFromAnAmbiguousSlot() async throws {
        try await withDAV("incomplete_listing.py") { base in
            let root = base.appendingPathComponent("timeout")
            let c = DAVAccessCredentials(endpoint: root, username: "fixture", password: "fixture", connectionID: UUID().uuidString)
            let journal = try ProviderRecovery.directory(c)
            defer { try? FileManager.default.removeItem(at: journal) }
            let folder = try await ProviderDAVWrites.require(root.appendingPathComponent("folder"), c)
            do {
                try await ProviderDAVWrites.delete(folder, recursive: false, c)
                Issue.record("Timed-out DELETE should be reported for recovery")
            } catch ProviderWriteError.recovery(let slot, _) {
                await ProviderRecovery.recover(c)
                let summary = try await URLSession.shared.data(from: root).0
                #expect(String(decoding: summary, as: UTF8.self) == "\(slot) 1 1 4")
            }
        }
    }

    @Test func corruptSameLengthReplacementKeepsBackupAndWithholdsConfirmation() async throws {
        try await withDAV("upload_server.py") { base in
            let root = base.appendingPathComponent("enhanced-corrupt")
            let c = DAVAccessCredentials(endpoint: root, username: "fixture", password: "fixture", connectionID: UUID().uuidString)
            let journal = try ProviderRecovery.directory(c)
            defer { try? FileManager.default.removeItem(at: journal) }
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            let original = Data("before".utf8)
            try original.write(to: file)
            let remote = try await ManagedUpload.send(file: file, name: "report", directory: root, credentials: c) { _, _ in }
            try Data("edited".utf8).write(to: file)
            do {
                _ = try await ProviderDAVWrites.replace(remote, to: remote.url, contents: file, c, verifyContents: true,
                    record: { _, _ in Issue.record("Should not save a receipt after a hash mismatch") },
                    warning: { _ in }, progress: { _, _ in })
                Issue.record("Accepted same-length server corruption")
            } catch ProviderWriteError.recovery(let backup, _) {
                let data = try await URLSession.shared.data(from: root.appendingPathComponent(backup)).0
                #expect(data == original)
            }
        }
    }

    @Test func ambiguousDirectoryResponsesAreNotProofOfEmptiness() throws {
        let root = URL(string: "https://example.test/dav")!
        let folder = """
        <d:response><d:href>/dav/</d:href><d:propstat><d:prop>
        <d:resourcetype><d:collection/></d:resourcetype></d:prop>
        <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
        """
        for invalid in [folder, "<response/>", "<d:error/>", "<d:response/>",
                        "<d:response><d:href>one</d:href><d:href>two</d:href></d:response>"] {
            let body = Data("<d:multistatus xmlns:d=\"DAV:\">\(folder)\(invalid)</d:multistatus>".utf8)
            #expect(throws: DAVFileError.malformed) {
                try DAVFiles.parseListing(body, directory: root, endpoint: root, requireComplete: true)
            }
        }
    }
}

extension MutationSafetyTests {
    @Test func auditRegressionDefaultEdit() async throws {
        try await withDAV("upload_server.py") { base in
            let root = base.appendingPathComponent("enhanced-corrupt")
            let c = DAVAccessCredentials(endpoint: root, username: "fixture", password: "fixture", connectionID: UUID().uuidString)
            let journal = try ProviderRecovery.directory(c)
            defer { try? FileManager.default.removeItem(at: journal) }
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            let original = Data("before".utf8)
            try original.write(to: file)
            let remote = try await ManagedUpload.send(file: file, name: "report", directory: root, credentials: c) { _, _ in }
            try Data("edited".utf8).write(to: file)
            do {
                _ = try await ProviderDAVWrites.replace(remote, to: remote.url, contents: file, c,
                    record: { _, _ in Issue.record("Should not issue a receipt for corrupt bytes") },
                    warning: { _ in }, progress: { _, _ in })
                Issue.record("Default replacement accepted same-size corruption")
            } catch ProviderWriteError.recovery(let backup, _) {
                let bytes = try await URLSession.shared.data(from: root.appendingPathComponent(backup)).0
                #expect(bytes == original)
                let count = try await URLSession.shared.data(from: base.appendingPathComponent("count-backups")).0
                #expect(String(decoding: count, as: UTF8.self) == "1")
                #expect(try ProviderRecovery.recordCount(c) == 1)
            }
        }
    }
}
