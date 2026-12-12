import Foundation
import Testing
@testable import KCloudPlus

struct TransferTelemetryTests {
    @Test func estimateNeedsMeasuredBytesAndExpiresWhenIdle() {
        var meter = TransferRateMeter(bytes: 200, at: 100)
        #expect(meter.estimates(total: 2_200, at: 100).speed == nil)
        meter.observe(bytes: 400, at: 100.2)
        #expect(meter.estimates(total: 2_200, at: 100.2).remaining == nil)
        meter.observe(bytes: 1_200, at: 101)
        #expect(meter.estimates(total: 2_200, at: 101).speed == 1_000)
        #expect(meter.estimates(total: 2_200, at: 101).remaining == 1)
        #expect(meter.estimates(total: nil, at: 101).speed == 1_000)
        #expect(meter.estimates(total: nil, at: 101).remaining == nil)
        #expect(meter.estimates(total: 1_200, at: 101).speed == nil)
        #expect(meter.estimates(total: 2_200, at: 106).speed == nil)
        meter.observe(bytes: 1_500, at: 107)
        #expect(meter.estimates(total: 2_200, at: 107).speed == nil)
        meter.observe(bytes: 0, at: 108)
        #expect(meter.estimates(total: 2_200, at: 108).remaining == nil)
        meter.observe(bytes: 40, at: 109)
        #expect(meter.estimates(total: 80, at: 109).remaining == 1)
    }

    @Test func directionalChartsUseMeasuredBytesKeepGapsAndStopRefreshingWhileIdle() throws {
        func running(_ direction: String, speed: Double?) throws -> CloudTransferItem {
            let row: [String:Any] = ["id": UUID().uuidString, "account": "test", "name": "sample",
                                     "bytesDone": 100, "state": "running", "message": "", "date": 100.0,
                                     "isFinder": true, "direction": direction]
            var item = try JSONDecoder().decode(CloudTransferItem.self, from: JSONSerialization.data(withJSONObject: row))
            item.speedBytesPerSecond = speed
            return item
        }
        let first = try running("upload", speed: 12), second = try running("upload", speed: 20)
        var incoming = try running("download", speed: nil)
        var chart = TransferRateHistory()
        func sample(jobs: [CloudTransferItem], at now: TimeInterval) -> Bool { chart.sample(jobs: jobs, at: now) }
        #expect(sample(jobs: [first, second, incoming], at: 100))
        #expect(chart.values(upload: true, at: 100) == [32])
        #expect(chart.values(upload: false, at: 100) == [nil])
        incoming.speedBytesPerSecond = 9
        incoming.bytesDone += 12
        #expect(!sample(jobs: [incoming], at: 100.9))
        #expect(sample(jobs: [first, second, incoming], at: 102))
        #expect(chart.values(upload: true, at: 102) == [32, nil, nil])
        #expect(chart.values(upload: false, at: 102) == [nil, nil, 9])
        #expect(!sample(jobs: [], at: 108))
        #expect(chart.values(upload: false, at: 108).last == .some(nil))
        #expect(sample(jobs: [], at: 132))
        #expect(chart.values(upload: true, at: 132).isEmpty)
        #expect(!sample(jobs: [], at: 133))
        for t in 200..<250 {
            incoming.bytesDone += 10
            _ = chart.sample(jobs: [incoming], at: Double(t))
        }
        #expect(chart.values(upload: false, at: 249) == Array(repeating: 9, count: 30))
    }

    @MainActor private func makeCloud(in directory: URL) throws -> CloudModel {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("settings.json")
        let config = AppConfiguration(profile: ConnectionProfile(endpoint: URL(string: "https://example.test/dav")!,
                                                                  username: "fixture", credentialID: "test"))
        try JSONEncoder().encode(config).write(to: file)
        return CloudModel(file: file)
    }

    @MainActor @Test func realDownloadCancelsAndQuitWaitsForCleanup() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cloud = try makeCloud(in: root)
        let history = root.appendingPathComponent("transfers.json")
        let work = WorkspaceModel(cloud: cloud, historyFile: history)
        let id = UUID()
        func event(_ state: CloudTransferState, _ bytes: Int64) {
            work.recordDownload(id: id, account: "test", name: "fixture", state: state, bytesDone: bytes, totalBytes: 200)
        }
        event(.running, 0)
        event(.running, 80)
        event(.running, 20)
        work.finishCancelledDownloadIfActive(id: id, account: "other", name: "other fixture")
        #expect(work.activeDownloadCount == 1 && work.activeUploadCount == 0)
        #expect(work.currentProgress == 0.4 && work.jobs.first?.canCancel == false)
        var cleaned = false
        work.registerDownloadCancellation(id: id) {
            Task { @MainActor in
                await Task.yield()
                cleaned = true
                work.finishCancelledDownloadIfActive(id: id, account: "test", name: "fixture")
            }
        }
        #expect(work.jobs.first?.canCancel == true)
        await work.cancelManagedForQuit()
        #expect(cleaned && !work.hasManagedWork && work.activeTransferCount == 0)
        event(.running, 180)
        work.finishCancelledDownloadIfActive(id: id, account: "test", name: "fixture")
        work.finishCancelledDownloadIfActive(id: UUID(), account: "test", name: "never downloaded")
        #expect(work.jobs.count == 1)
        #expect(work.jobs.first?.state == .cancelled && work.jobs.first?.bytesDone == 80)
        let restored = WorkspaceModel(cloud: cloud, historyFile: history)
        #expect(restored.jobs.first?.direction == "download" && restored.jobs.first?.canRetry == false)
        #expect(restored.jobs.first?.estimatedSecondsRemaining == nil)
    }

    @MainActor @Test func interruptedLegacyUploadRestoresWithoutSpeedOrDownloadControls() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cloud = try makeCloud(in: root)
        let history = root.appendingPathComponent("transfers.json")
        let row: [String:Any] = ["id": UUID().uuidString, "account": "test", "name": "legacy", "bytesDone": 80,
                                 "totalBytes": 200, "state": "running", "message": "", "date": 0.0, "isFinder": false]
        try JSONSerialization.data(withJSONObject: [row]).write(to: history)
        let work = WorkspaceModel(cloud: cloud, historyFile: history)
        let item = try #require(work.jobs.first)
        #expect(item.isUpload && item.direction == nil && item.state == .failed)
        #expect(item.speedBytesPerSecond == nil && !item.canCancel && item.canRetry)
        work.recordDownload(id: UUID(), account: "different", name: "other", state: .running, bytesDone: 10, totalBytes: 20)
        #expect(work.jobs.count == 1)
    }

    @MainActor @Test func pausedDownloadRemainsResumableAfterRelaunchAndTerminalRecordCanBeRemoved() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cloud = try makeCloud(in: root)
        let history = root.appendingPathComponent("transfers.json")
        let work = WorkspaceModel(cloud: cloud, historyFile: history)
        let id = UUID()
        let url = URL(string: "https://example.test/dav/sample")!
        let entry = DAVEntry(url: url, name: "sample", isDirectory: false, size: 100, createdAt: nil, modifiedAt: nil, etag: nil)
        work.recordDownload(id: id, account: "test", name: entry.name, state: .running, bytesDone: 40, totalBytes: 100,
                            entry: entry, pin: true)
        var stopped = false
        work.registerDownloadCancellation(id: id) { stopped = true }
        #expect(work.jobs.first?.canPause == true)
        work.pause(id)
        #expect(stopped && work.jobs.first?.canCancel == false)
        work.finishCancelledDownloadIfActive(id: id, account: "test", name: entry.name)
        #expect(work.jobs.first?.state == .paused && work.jobs.first?.bytesDone == 40)
        work.removeRecord(id)
        #expect(work.jobs.count == 1)

        let restored = WorkspaceModel(cloud: cloud, historyFile: history)
        #expect(restored.jobs.first?.canResume == true)
        #expect(restored.beginDownloadResume(id: id, account: "other") == false)
        #expect(restored.beginDownloadResume(id: id, account: "test"))
        #expect(restored.jobs.first?.state == .running && restored.jobs.first?.bytesDone == 0)
        restored.recordDownload(id: id, account: "test", name: entry.name, state: .succeeded, bytesDone: 100, totalBytes: 100)
        restored.removeRecord(id)
        #expect(restored.jobs.isEmpty)
        let saved = WorkspaceModel(cloud: cloud, historyFile: history)
        #expect(saved.jobs.isEmpty)
    }

    @MainActor @Test func batchClearedIssuesRemainSearchableAfterTransferRemovalAndRelaunch() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cloud = try makeCloud(in: root)
        let history = root.appendingPathComponent("transfers.json")
        let work = WorkspaceModel(cloud: cloud, historyFile: history)
        let original = UUID()
        work.recordDownload(id: original, account: "test", name: "original", state: .failed,
                            bytesDone: 0, totalBytes: 10, message: "网络连接已断开。")
        let second = UUID()
        work.recordDownload(id: second, account: "test", name: "another failure", state: .failed,
                            bytesDone: 0, totalBytes: 10, message: "服务器暂时无法读取。")
        work.recordDownload(id: UUID(), account: "test", name: "finished", state: .succeeded, bytesDone: 10, totalBytes: 10)
        work.recordDownload(id: UUID(), account: "test", name: "cancelled", state: .cancelled, bytesDone: 2, totalBytes: 10)
        work.recordDownload(id: UUID(), account: "foreign", name: "other account", state: .failed, bytesDone: 2, totalBytes: 10)
        work.clearCompletedTransfers()
        #expect(Set(work.jobs.map(\.id)) == [original, second])
        let events = Set(work.syncIssues.map(\.eventKey))
        #expect(events.count == 2)
        work.clearIssues(events.union(["stale-event"]))
        #expect(work.syncIssues.isEmpty && work.jobs.count == 2)
        #expect(work.clearedSyncIssues.count == 2)
        work.removeRecord(original)
        work.removeRecord(second)

        let restored = WorkspaceModel(cloud: cloud, historyFile: history)
        #expect(restored.jobs.isEmpty && restored.syncIssues.isEmpty)
        #expect(Set(restored.clearedSyncIssues.map(\.id)) == events)
        #expect(restored.clearedSyncIssues.contains { $0.name == "original" && $0.reason == "网络连接已断开。" })
        restored.recordDownload(id: UUID(), account: "test", name: "new failure", state: .failed, bytesDone: 0, totalBytes: 10)
        #expect(restored.syncIssues.map(\.name) == ["new failure"])
    }

    @MainActor @Test func legacyHiddenIssueKeysCanBeFoundAfterMigration() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cloud = try makeCloud(in: root)
        let history = root.appendingPathComponent("transfers.json")
        let work = WorkspaceModel(cloud: cloud, historyFile: history)
        work.recordDownload(id: UUID(), account: "test", name: "legacy", state: .failed, bytesDone: 0, totalBytes: 10)
        let issue = try #require(work.syncIssues.first)
        let previous = ["test": Set([issue.eventKey])]
        try JSONEncoder().encode(previous).write(to: root.appendingPathComponent("archived-sync-issues.json"))
        let restored = WorkspaceModel(cloud: cloud, historyFile: history)
        #expect(restored.syncIssues.isEmpty && restored.clearedSyncIssues.map(\.name) == ["legacy"])
        #expect(restored.clearedSyncIssues.first?.clearedAt == nil)
    }

    @MainActor @Test func recentConfirmedUploadsSurviveQueueCleanupAndDeduplicateDestination() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cloud = try makeCloud(in: root)
        let history = root.appendingPathComponent("uploads.json")
        let now = Date()
        func upload(_ name: String, age: TimeInterval, account: String = "test") -> [String: Any] {
            let time = now.addingTimeInterval(-age).timeIntervalSinceReferenceDate
            return ["id": UUID().uuidString, "account": account, "name": name, "bytesDone": 10,
                    "totalBytes": 10, "state": "succeeded", "message": "", "date": time, "isFinder": false,
                    "direction": "upload", "directory": "https://example.test/dav",
                    "uploadConfirmation": ["name": name, "bytes": 10, "confirmedAt": time]]
        }
        let rows = [upload("first", age: 10), upload("first", age: 20), upload("second", age: 30),
                    upload("old", age: 8 * 24 * 60 * 60), upload("foreign", age: 40, account: "other")]
        try JSONSerialization.data(withJSONObject: rows).write(to: history)
        let workspace = WorkspaceModel(cloud: cloud, historyFile: history)
        #expect(workspace.recentUploads.map(\.name) == ["first", "second"])
        workspace.clearCompletedTransfers()
        #expect(workspace.jobs.isEmpty)
        let restored = WorkspaceModel(cloud: cloud, historyFile: history)
        #expect(restored.recentUploads.map(\.name) == ["first", "second"])
    }

    @Test func notificationThrottleSuppressesRepeatedFailureWithoutSuppressingOtherItems() {
        var throttle = IssueNotificationThrottle()
        let now = Date()
        let decisions = [
            throttle.admits("same-upload", now: now),
            throttle.admits("same-upload", now: now.addingTimeInterval(1)),
            throttle.admits("other-download", now: now.addingTimeInterval(1)),
            throttle.admits("same-upload", now: now.addingTimeInterval(300))
        ]
        #expect(decisions == [true, false, true, true])
    }
}

extension TransferTelemetryTests {
    @MainActor @Test func uploadEvidenceSurvivesCleanupRestartAndRejectsForeignAccount() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cloud = try makeCloud(in: root)
        let history = root.appendingPathComponent("uploads.json")
        let id = UUID(), batch = UUID()
        let instant = Date().addingTimeInterval(-2)
        let time = instant.timeIntervalSinceReferenceDate
        let file: [String: Any] = ["id": id.uuidString, "account": "test", "name": "file",
            "bytesDone": 7, "totalBytes": 7, "state": "succeeded", "message": "", "date": time, "isFinder": false,
            "direction": "upload", "directory": "https://example.test/dav", "uploadBatchID": batch.uuidString,
            "uploadConfirmation": ["name": "file", "bytes": 7, "confirmedAt": time]]
        try JSONSerialization.data(withJSONObject: [file]).write(to: history)
        let work = WorkspaceModel(cloud: cloud, historyFile: history)
        let job = try #require(work.jobs.first)
        let recent = try #require(work.recentUploads.first)
        #expect(work.uploadStatus(for: job) == work.uploadStatus(for: recent))
        let original = UploadFingerprint(bytes: 7, sha256: Data(repeating: 1, count: 32))
        let replaced = UploadFingerprint(bytes: 7, sha256: Data(repeating: 2, count: 32))
        let baseline = UploadBaseline(fingerprint: original, uploadedAt: recent.date)
        let target = FinderVerificationTarget(remote: URL(string: "https://example.test/dav/file")!,
            baseline: nil, previousPath: nil, firstMovedAt: nil, lastMovedAt: nil)
        work.recordContentCheck(target: target, account: "other", baseline: baseline, readback: replaced)
        #expect(work.cloudUploadChecks.isEmpty)
        work.recordContentCheck(target: target, account: "test", baseline: baseline, readback: replaced)
        #expect(work.uploadStatus(for: job)?.needsAttention == true)
        #expect(work.uploadBatches.first?.needsAttentionCount == 1)
        #expect(work.uploadBatches.first?.items.first?.statusTitle == work.uploadStatus(for: recent)?.title)
        work.clearCompletedTransfers()
        let restored = WorkspaceModel(cloud: cloud, historyFile: history)
        let item = try #require(restored.recentUploads.first)
        #expect(restored.jobs.isEmpty)
        #expect(restored.uploadStatus(for: item)?.needsAttention == true)
        restored.recordContentCheck(target: target, account: "test", baseline: baseline, readback: original)
        #expect(restored.uploadStatus(for: item)?.title == "内容已验证")
        #expect(restored.uploadBatches.first?.items.first?.statusTitle == "内容已验证")
        #expect(restored.uploadBatches.first?.needsAttentionCount == 0)
    }
}

extension TransferTelemetryTests {
    @MainActor @Test func auditRegressionBrokenRowDoesNotEraseQueuedUploadOnQuit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cloud = try makeCloud(in: root)
        let history = root.appendingPathComponent("transfers.json")
        let source = root.appendingPathComponent("fixture.txt")
        try Data("original".utf8).write(to: source)
        let id = UUID()
        let task: [String: Any] = [
            "id":id.uuidString, "name":source.lastPathComponent, "account":"test",
            "bytesDone":0, "state":"queued", "message":"", "isFinder":false,
            "date":Date().timeIntervalSinceReferenceDate, "direction":"upload",
            "notBefore":Date().addingTimeInterval(86400).timeIntervalSinceReferenceDate,
            "file":source.absoluteString, "directory":"https://example.test/dav",
            "uploadBatchID":UUID().uuidString
        ]
        let good = try JSONSerialization.data(withJSONObject: [task])
        _ = try JSONDecoder().decode([CloudTransferItem].self, from: good)
        let mixed = Data(good.dropLast()) + Data(",{}]".utf8)
        try mixed.write(to: history)
        let workspace = WorkspaceModel(cloud: cloud, historyFile: history)
        await workspace.prepareManagedForQuit(keepingUploads: true)
        let saved = try Data(contentsOf: history)
        let recovered = try JSONDecoder().decode([CloudTransferItem].self, from: saved)
        #expect(recovered.count == 1)
        #expect(recovered.first?.state == .paused)
        #expect(!workspace.recoveryNotice.isEmpty)
        #expect(try Data(contentsOf: source) == Data("original".utf8))
        #expect(String(decoding: saved, as: UTF8.self).contains(id.uuidString))
    }
}
