import Foundation
import Testing
@testable import KCloudPlus

struct UploadBatchTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func event(_ id: UUID, _ target: String, _ seconds: TimeInterval, _ result: UploadBatch.Result,
                       batch: UUID? = nil, folder: String? = nil, resolvedBy: UUID? = nil) -> UploadBatch.Observation {
        let date = start.addingTimeInterval(seconds)
        return .init(item: .init(id: id, name: "fixture", result: result, date: date, detail: "", folderID: folder),
                     batchID: batch, target: target, targetName: target, origin: batch == nil ? .finder : .app,
                     updated: date, resolvedBy: resolvedBy)
    }

    @Test func exactSelectionsStaySeparateAndKeepTheirCompletedReceipts() throws {
        let first = UUID(), second = UUID()
        let jobs = [event(UUID(), "target", 0, .verified, batch: first),
                    event(UUID(), "target", 1, .waiting, batch: first),
                    event(UUID(), "target", 2, .failed, batch: second)]
        let record = UploadBatch.merging(jobs, into: [])
        #expect(record.count == 2)
        #expect(record.first(where: { $0.id == first })?.items.count == 2)
        let reopened = try JSONDecoder().decode([UploadBatch].self, from: JSONEncoder().encode(record))
        let afterClearingJobs = UploadBatch.merging([jobs[1], jobs[2]], into: reopened)
        #expect(afterClearingJobs == reopened)
    }

    @Test func confirmedConflictRequiresReviewUntilCleared() {
        let review = UploadBatch.Result(state: .succeeded, confirmed: true, needsReview: true, archived: false)
        #expect(review == .review)
        #expect(review.needsAttention)
        #expect(UploadBatch.Result(state: .succeeded, confirmed: true, needsReview: true, archived: true) == .archived)
        #expect(UploadBatch.Result(state: .succeeded, confirmed: true, needsReview: false, archived: false) == .verified)
    }

    @Test func deletingLocalFailureArchivesItsReceiptAndDoesNotClearMissingFinderEvents() throws {
        let app = UUID(), native = UUID()
        let jobs = [event(UUID(), "target", 0, .failed, batch: app), event(native, "finder", 1, .failed)]
        let updated = UploadBatch.merging([], into: UploadBatch.merging(jobs, into: []))
        let local = try #require(updated.first { $0.id == app })
        #expect(local.items.first?.result == .archived)
        #expect(local.needsAttentionCount == 0)
        #expect(updated.first { $0.id == native }?.needsAttentionCount == 1)
    }

    @Test func openBatchesSurviveTheReceiptLimit() {
        let failed = UUID(), review = UUID()
        var rows = [event(UUID(), "target", 0, .failed, batch: failed), event(review, "finder", 1, .review)]
        rows += (2...52).map { event(UUID(), "target", Double($0), .verified, batch: UUID()) }
        let merged = UploadBatch.merging(rows, into: [])
        #expect(merged.count == 42)
        #expect(Set(merged.filter { $0.needsAttentionCount > 0 }.map(\.id)) == [failed, review])
    }

    @Test @MainActor func failedSourceSurvivesTransferHistoryLimitUntilItsAttemptIsArchived() throws {
        let id = UUID(), attempt = UUID(), bookmark = Data([1, 2, 3])
        let fixture: [String: Any] = ["id": id.uuidString, "account": "qa", "name": "source", "state": "failed",
                                      "isFinder": false, "direction": "upload", "bytesDone": 4, "message": "failed",
                                      "date": 1.0, "attempt": attempt.uuidString, "bookmark": bookmark.base64EncodedString()]
        let failed = try JSONDecoder().decode(CloudTransferItem.self, from: JSONSerialization.data(withJSONObject: fixture))
        let finished = (1...110).map { _ in
            var row = failed
            row.id = UUID()
            row.state = .succeeded
            return row
        }
        let key = "transfer:" + id.uuidString + ":" + attempt.uuidString
        let kept = WorkspaceModel.retainedTransfers(finished + [failed], cleared: ["another-account": [key]])
        #expect(kept.count == 101)
        let match = try #require(kept.first { $0.id == id })
        let saved = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(match)) as? [String: Any])
        #expect(saved["bookmark"] as? String == bookmark.base64EncodedString())
        #expect(WorkspaceModel.retainedTransfers(finished + [failed], cleared: ["qa": [key]]).count == 100)
    }

    @Test func finderDirectoryTreeAndSuccessfulRetryAppearTogether() throws {
        let folder = UUID(), failed = UUID(), retried = UUID(), separate = UUID()
        let records = [event(folder, "parent", 0, .completed, folder: "new-folder"),
                       event(failed, "new-folder", 8, .failed)]
        let saved = UploadBatch.merging(records, into: [])
        #expect(saved.count == 1)
        #expect(saved.first?.needsAttentionCount == 1)
        let later = [event(failed, "new-folder", 8, .failed, resolvedBy: retried),
                     event(retried, "new-folder", 115, .verified),
                     event(separate, "elsewhere", 116, .verified)]
        let updated = UploadBatch.merging(later, into: saved)
        let original = try #require(updated.first { $0.id == folder })
        #expect(updated.count == 2)
        #expect(original.needsAttentionCount == 0)
        #expect(Set(original.items.map(\.id)) == [folder, retried])
    }
}

extension UploadBatchTests {
    @Test func missingFinderEventsWaitForAuthoritativePollAndRecoverByTransferIdentity() throws {
        let id = UUID()
        let initial = UploadBatch.merging([event(id, "folder", 0, .uploading)], into: [], at: start)
        let noPoll = UploadBatch.merging([], into: initial, at: start.addingTimeInterval(900), finderSnapshot: false)
        #expect(initial == noPoll)
        let pending = UploadBatch.merging([], into: initial, at: start.addingTimeInterval(10))
        #expect(pending.first?.pendingCount == 1)
        let restored = try JSONDecoder().decode([UploadBatch].self, from: JSONEncoder().encode(pending))
        let missing = UploadBatch.merging([], into: restored, at: start.addingTimeInterval(56))
        let uncertain = try #require(missing.first)
        #expect(uncertain.pendingCount == 0)
        #expect(uncertain.needsAttentionCount == 1)
        let rule = BatchAlertRule(batchID: uncertain.id, members: [id], notify: true, awake: true)
        #expect(rule.results(in: uncertain) == [.unknown])
        let completion = BatchCompletionNotice(batch: uncertain, results: rule.results(in: uncertain))
        #expect(completion.title.contains("待核实"))
        let returned = UploadBatch.merging([event(id, "folder", 70, .verified)], into: missing, at: start.addingTimeInterval(71))
        #expect(returned.count == 1)
        #expect(returned.first?.needsAttentionCount == 0)
        #expect(returned.first?.items.first?.result == .verified)
        #expect(returned.first?.items.first?.missingSince == nil)
    }

    @Test func overflowOfProviderReceiptsNeverInfersSuccessfulUploads() throws {
        let events = (0..<423).map { event(UUID(), "target", Double($0) / 10, .uploading) }
        let before = UploadBatch.merging(events, into: [], at: start)
        let received = events.suffix(400).map { event($0.item.id, "target", 50, .verified) }
        let first = UploadBatch.merging(received, into: before, at: start.addingTimeInterval(60))
        let after = UploadBatch.merging(received, into: first, at: start.addingTimeInterval(110))
        let batch = try #require(after.first)
        #expect(batch.pendingCount == 0)
        #expect(batch.needsAttentionCount == 23)
        #expect(batch.items.filter { $0.result == .verified }.count == 400)
    }

    @Test func receiptSummaryDistinguishesFoldersAndFiles() throws {
        let records = [event(UUID(), "target", 0, .completed, folder: "one"),
                       event(UUID(), "target", 1, .completed, folder: "two"),
                       event(UUID(), "target", 2, .verified)]
        let batch = try #require(UploadBatch.merging(records, into: []).first)
        #expect(batch.summary.contains("1 个文件有上传回执"))
        #expect(batch.summary.contains("2 个文件夹已处理"))
    }

    @Test func receiptOrderingKeepsFailuresVisibleAndRequiresStrongProofToClearMismatch() throws {
        let original = UploadConfirmation(name: "doc", bytes: 731, confirmedAt: start, etag: nil, modifiedAt: nil)
        let oldFailure = UploadCloudCheck(result: .missing, checkedAt: start.addingTimeInterval(-2), name: nil)
        #expect(UploadStatus(receipt: original, check: oldFailure)?.title == "上传时大小一致")
        let offline = UploadCloudCheck.failed(DAVProbeError.network(NSURLErrorNotConnectedToInternet), finder: false, at: start.addingTimeInterval(1))
        #expect(offline.failure == .transient)
        #expect(UploadStatus(receipt: original, check: offline)?.needsAttention == true)
        let mismatch = UploadCloudCheck(result: .contentMismatch, checkedAt: start.addingTimeInterval(2), name: "doc")
        let weak = UploadCloudCheck(result: .sizeOnly, checkedAt: start.addingTimeInterval(3), name: "doc")
        #expect(weak.superseding(mismatch) == mismatch)
        let verified = UploadCloudCheck(result: .contentMatched, checkedAt: start.addingTimeInterval(4), name: "doc")
        #expect(verified.superseding(mismatch) == verified)
        #expect(mismatch.superseding(verified) == verified)
        #expect(UploadStatus(receipt: original, check: verified)?.title == "内容已验证")
        let auth = UploadCloudCheck.failed(DAVProbeError.http(403), finder: true)
        #expect(auth.failure == .authorization)
        var enhanced = original
        enhanced.contentVerifiedAt = start.addingTimeInterval(5)
        #expect(UploadStatus(receipt: enhanced, check: weak)?.title == "内容已验证")
        let decoded = try JSONDecoder().decode(UploadConfirmation.self, from: JSONEncoder().encode(original))
        #expect(decoded.contentVerifiedAt == nil)
    }
}
