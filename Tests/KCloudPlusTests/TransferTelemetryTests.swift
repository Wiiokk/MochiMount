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
}
