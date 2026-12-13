import Foundation
import Testing
@testable import KCloudPlus

struct TransferLedgerTests {
    private func withFiles(_ test: (URL, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("transfers.json")
        try test(file, file.appendingPathExtension("previous"))
    }

    private func row(_ id: UUID = UUID(), state: String = "queued", retries: Int = 0) -> [String: Any] {
        ["id": id.uuidString, "name": "sample", "account": "test", "state": state,
         "bytesDone": 6, "isFinder": false, "direction": "upload", "date": 0, "message": "",
         "recoveryCount": retries]
    }

    private func jobs(_ rows: [[String: Any]]) throws -> [CloudTransferItem] {
        try JSONDecoder().decode([CloudTransferItem].self, from: JSONSerialization.data(withJSONObject: rows))
    }

    @MainActor @Test func stopSurvivesImmediateReloadBeforeRunnerCleanup() throws {
        try withFiles { file, _ in
            let config = file.deletingLastPathComponent().appendingPathComponent("fixture.json")
            let profile = ConnectionProfile(endpoint: URL(string: "https://example.test/dav")!,
                                            username: "fixture", credentialID: "test")
            try JSONEncoder().encode(AppConfiguration(profile: profile)).write(to: config)
            let id = UUID()
            var live = row(id, state: "running")
            live["file"] = "file:///example.dat"
            live["directory"] = "https://example.test/dav"
            live["uploadBatchID"] = UUID().uuidString
            let otherID = UUID()
            let running = try jobs([live, row(otherID)])
            for stop in [WorkspaceModel.Stop.pause, .cancel, .keepForRestart] {
                try TransferLedger.write(running, to: file)
                let snapshot = stop.checkpoint(running, runningID: id)
                try TransferLedger.write(snapshot, to: file)
                let model = WorkspaceModel(cloud: CloudModel(file: config), historyFile: file)
                let restored = try #require(model.jobs.first { $0.id == id })
                let expected: CloudTransferState = stop == .pause ? .paused : stop == .cancel ? .cancelled : .queued
                #expect(restored.state == expected)
                #expect(snapshot[1] == running[1])
                #expect(running[0].state == .running)
            }
            var committed = running
            committed[0].state = .succeeded
            #expect(WorkspaceModel.Stop.cancel.checkpoint(committed, runningID: id) == committed)
        }
    }

    @Test func stopTakesPrecedenceOverRetryAndKeepingRemainingQueue() {
        typealias Stop = WorkspaceModel.Stop
        for request in [Stop.cancel, .pause] {
            #expect(Stop.onQuit(existing: request, keepingUploads: true) == request)
            #expect(Stop.resolution(for: DAVProbeError.http(503), requested: request) == request)
            #expect(Stop.resolution(for: CancellationError(), requested: request) == request)
            #expect(Stop.resolution(for: ManagedUploadError.cleanup(CancellationError(), "tmp"), requested: request) == request)
        }
        #expect(Stop.onQuit(existing: nil, keepingUploads: true) == .keepForRestart)
        #expect(Stop.onQuit(existing: nil, keepingUploads: false) == .cancel)
        #expect(Stop.resolution(for: DAVProbeError.http(503), requested: nil) == nil)
    }

    @Test func firstSaveSeedsPrivateSnapshotButOnlyPrimaryCanResume() throws {
        try withFiles { file, backup in
            let items = try jobs([row(), row(state: "running"), row(state: "succeeded")])
            try TransferLedger.write(items, to: file)
            #expect(TransferLedger.load(file).items == items)
            #expect(try Data(contentsOf: file) == Data(contentsOf: backup))
            let attributes = try FileManager.default.attributesOfItem(atPath: backup.path)
            #expect(attributes[.posixPermissions] as? Int == 0o600)
            try FileManager.default.removeItem(at: file)
            let recovered = TransferLedger.load(file)
            #expect(recovered.items.map(\.state) == [.paused, .paused, .succeeded])
            #expect(!recovered.blocked && !recovered.notice.isEmpty)
        }
    }

    @Test func emptyPrimaryDoesNotResurrectOldJobsOrRotateOnUnchangedSave() throws {
        try withFiles { file, backup in
            let items = try jobs([row()])
            try TransferLedger.write(items, to: file)
            try TransferLedger.write([], to: file)
            try TransferLedger.write([], to: file)
            #expect(TransferLedger.load(file).items.isEmpty)
            #expect(try JSONDecoder().decode([CloudTransferItem].self, from: Data(contentsOf: backup)) == items)
        }
    }

    @Test func duplicateRowsCannotReplaceLastGoodSnapshot() throws {
        try withFiles { file, backup in
            try TransferLedger.write(jobs([row()]), to: file)
            let saved = try Data(contentsOf: backup)
            let duplicate = UUID(), safe = UUID()
            let collision = [row(duplicate), row(duplicate, state: "cancelled"), row(safe)]
            try JSONSerialization.data(withJSONObject: collision).write(to: file)
            let recovered = TransferLedger.load(file)
            #expect(recovered.items.map(\.id) == [safe])
            #expect(recovered.items.first?.state == .paused)
            try TransferLedger.write(recovered.items, to: file)
            #expect(try Data(contentsOf: backup) == saved)
            #expect(TransferLedger.load(file).items == recovered.items)
        }
    }

    @Test func salvageDamagedSnapshotOnceAndSkipInvalidRetryCount() throws {
        try withFiles { file, backup in
            let safe = UUID(), ambiguous = UUID()
            let truncated = Data("[{".utf8)
            let partial = try JSONSerialization.data(withJSONObject: [
                row(ambiguous), ["id": ambiguous.uuidString], row(safe), row(retries: -1), row(retries: 5)
            ])
            try truncated.write(to: file)
            try partial.write(to: backup)
            for _ in 0..<2 {
                let rescued = TransferLedger.load(file)
                #expect(rescued.items.map(\.id) == [safe])
                #expect(rescued.items.first?.state == .paused)
                #expect(!rescued.blocked)
            }
            try TransferLedger.write(TransferLedger.load(file).items, to: file)
            let copies = try FileManager.default.contentsOfDirectory(at: file.deletingLastPathComponent(),
                includingPropertiesForKeys: nil).filter { $0.lastPathComponent.contains(".damaged-") }
            #expect(copies.count == 2)
            #expect(try Set(copies.map { try Data(contentsOf: $0) }) == [truncated, partial])
            #expect(try Data(contentsOf: file) == Data(contentsOf: backup))
        }
    }

    @Test func failedCheckpointLeavesPrimaryUntouchedAndMissingPrimaryBlocks() throws {
        try withFiles { file, backup in
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
            #expect(TransferLedger.load(file).blocked)
            let id = UUID()
            let original = try JSONSerialization.data(withJSONObject: [row(id)])
            try original.write(to: file)
            let cancelled = try jobs([row(id, state: "cancelled")])
            #expect(throws: Error.self) { try TransferLedger.write(cancelled, to: file) }
            #expect(try Data(contentsOf: file) == original)
            let stale = TransferLedger.load(file)
            #expect(stale.items.first?.state == .paused)
            #expect(!stale.notice.isEmpty)
            try FileManager.default.removeItem(at: backup)
            try TransferLedger.write(cancelled, to: file)
            let current = TransferLedger.load(file)
            #expect(current.items == cancelled && current.notice.isEmpty)
        }
    }

    @Test func completeDamageKeepsBothOriginalsBeforeAcceptingAFreshQueue() throws {
        try withFiles { file, backup in
            let first = Data("[".utf8), second = Data("[{".utf8)
            try first.write(to: file)
            try second.write(to: backup)
            let result = TransferLedger.load(file)
            #expect(!result.blocked && result.items.isEmpty && !result.notice.isEmpty)
            try TransferLedger.write([], to: file)
            #expect(TransferLedger.load(file).notice.isEmpty)
            let copies = try FileManager.default.contentsOfDirectory(at: file.deletingLastPathComponent(),
                includingPropertiesForKeys: nil).filter { $0.lastPathComponent.contains(".damaged-") }
            #expect(copies.count == 2)
            #expect(try Set(copies.map { try Data(contentsOf: $0) }) == [first, second])
        }
    }

    @Test func invalidWritesDoNotDisplaceEitherCopy() throws {
        try withFiles { file, backup in
            let item = row()
            try TransferLedger.write(jobs([item]), to: file)
            let saved = try Data(contentsOf: file)
            for invalid in [[item, item], [row(retries: -1)]] {
                let bad = try jobs(invalid)
                #expect(throws: Error.self) { try TransferLedger.write(bad, to: file) }
                #expect(try Data(contentsOf: file) == saved)
                #expect(try Data(contentsOf: backup) == saved)
            }
        }
    }
}
