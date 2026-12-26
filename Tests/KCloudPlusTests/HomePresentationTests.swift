import Foundation
import Testing
@testable import KCloudPlus

struct HomePresentationTests {
    @Test func extremeStoredLimitDoesNotOverflow() {
        #expect(QueuePlanning.ready(bytes: 1, used: .max, cap: .max, night: false, now: Date()) == nil)
        #expect(QueuePlanning.ready(bytes: 1, used: 1_000_000_000, cap: 1, night: false, now: Date()) != nil)
    }

    @Test func actionMatchesFinderAndAuthorizationState() {
        func state(_ health: ConnectionHealth, configured: Bool = true, expired: Bool = false,
                   repair: Bool = false, registered: Bool = true, enabled: Bool = true) -> HomeConnection {
            HomeConnection(configured: configured, authorizationFailed: expired, needsRepair: repair,
                           registered: registered, enabled: enabled, health: health)
        }
        #expect(state(.healthy, configured: false) == .setup)
        #expect(state(.healthy, expired: true, repair: true) == .authorize)
        #expect(state(.healthy, repair: true) == .repair)
        #expect(state(.needsAttention) == .repair)
        #expect(state(.idle, registered: false, enabled: false) == .enable)
        #expect(state(.healthy, enabled: false) == .approve)
        #expect(state(.offline).needsAttention)
        #expect(state(.offline).action == state(.healthy).action)
        #expect(!state(.healthy).needsAttention)
    }

    @Test func finderChangesDoNotMasqueradeAsFileUploads() throws {
        let object: [String: Any] = ["id": UUID().uuidString, "name": "项目", "state": "failed", "account": "test",
            "isFinder": true, "direction": "upload", "bytesDone": 0, "totalBytes": 0, "date": 123.0, "message": ""]
        var row = try JSONDecoder().decode(CloudTransferItem.self, from: JSONSerialization.data(withJSONObject: object))
        for (operation, title) in [("delete", "删除"), ("move", "移动"), ("rename", "改名"),
                                   ("metadata", "更新文件信息"), ("createFolder", "新建文件夹")] {
            row.operation = operation
            row.state = .failed
            #expect(row.operationTitle == title && row.stage == title + "失败")
            #expect(TransferPresentation(job: row, status: nil).warning)
            row.state = .running
            #expect(!row.awaitingReceipt && row.stage == "正在" + title)
            row.state = .succeeded
            #expect(!row.canCheckUpload)
            #expect(!TransferPresentation(job: row, status: nil).verified)
        }
        row.operation = "create"
        row.state = .running
        #expect(row.awaitingReceipt) // actual zero-byte file
    }

    @Test func verificationRequiresEvidenceFromCompletedAttempt() throws {
        let object: [String: Any] = ["id": UUID().uuidString, "name": "case.mov", "state": "running", "account": "test",
            "isFinder": false, "direction": "upload", "directory": "https://example.test/dav",
            "bytesDone": 100, "totalBytes": 100, "date": 123.0, "message": ""]
        var job = try JSONDecoder().decode(CloudTransferItem.self, from: JSONSerialization.data(withJSONObject: object))
        func row(_ check: UploadCloudCheck.Result) -> TransferPresentation {
            TransferPresentation(job: job, status: UploadStatus(receipt: nil, check: .init(result: check, checkedAt: Date(), name: nil)))
        }
        #expect(row(.contentMatched).title == "等待云端确认")
        #expect(!row(.contentMatched).verified)
        job.state = .succeeded
        #expect(TransferPresentation(job: job, status: nil).title == "未保存回执")
        #expect(row(.contentMatched).verified)
        #expect(!row(.sizeOnly).verified)
        #expect(!row(.matched).verified)
        #expect(row(.contentMismatch).warning)
        #expect(row(.missing).warning)
        job.state = .failed
        #expect(row(.contentMatched).warning)
        #expect(!row(.contentMatched).verified)
        job.state = .succeeded
        job.direction = "download"
        #expect(row(.contentMatched).evidence == nil)
    }

    @Test func missingOrInconsistentMeasurementsAreNeverPresentedAsComplete() throws {
        let app = CacheDiskUsage(heldBytes: 3, reclaimableBytes: 8, protectedBytes: 2, protection: ["同步中": 1])
        let finder = CacheDiskUsage(heldBytes: 9, reclaimableBytes: 4, protectedBytes: 4, protection: ["同步中": 4])
        let full = try #require(CacheDiskUsage.combined(app: app, finder: finder, finderEnabled: true))
        #expect(full.totalBytes == 30)
        #expect(full.protection?["同步中"] == 5)
        #expect(!full.isPartial)
        #expect(CacheDiskUsage.combined(app: nil, finder: nil, finderEnabled: true) == nil)
        #expect(CacheDiskUsage.combined(app: nil, finder: finder, finderEnabled: true)?.isPartial == true)
        #expect(CacheDiskUsage.combined(app: app, finder: finder, finderEnabled: false)?.totalBytes == 13)
        let damaged = CacheDiskUsage(heldBytes: .max, reclaimableBytes: 4)
        #expect(CacheDiskUsage.combined(app: damaged, finder: finder, finderEnabled: true)?.isPartial == true)
        #expect(CacheDiskUsage.combined(app: app, finder: .init(heldBytes: .max), finderEnabled: true)?.isPartial == true)
        #expect(CacheDiskUsage.combined(app: .init(heldBytes: -1), finder: nil, finderEnabled: false) == nil)
    }
}
