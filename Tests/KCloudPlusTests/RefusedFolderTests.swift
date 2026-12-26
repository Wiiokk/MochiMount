import Foundation
import Testing
@testable import KCloudPlus

struct RefusedFolderTests {
    private func row(_ delta: Double, name: String = "Work", account: String = "A",
                     override: [String: Any] = [:]) throws -> CloudTransferItem {
        var fixture: [String: Any] = [
            "id": UUID().uuidString, "name": name, "state": "failed", "done": 0,
            "message": MochiLanguage.refused, "direction": "upload", "operation": "createFolder",
            "parentID": "parent", "sourceUploadID": "origin", "issueKind": "failed",
            "started": (1_750_000_000 + delta) * 1_000
        ]
        fixture.merge(override) { _, new in new }
        return try JSONDecoder().decode(FinderActivity.self, from: JSONSerialization.data(withJSONObject: fixture))
            .transfer(account: account)
    }

    private func issue(_ job: CloudTransferItem) -> SyncIssue {
        let event = "transfer:" + job.id.uuidString
        return .init(id: event, name: job.name, sourceTitle: "Finder", operationTitle: "Create Folder",
                     date: job.date, reason: job.message, folderAttempt: job.refusedFolder,
                     eventKey: event, notificationGroup: event, jobID: job.id)
    }

    @Test func archivesOnlyObservedRefusalsAndKeepsBothNamesSearchable() throws {
        let start = try row(-28, name: "Untitled")
        let retries = try [-18, -9, -7, -5, -4, -2, 0].map { try row($0) }
        let selected = try #require(retries.last)
        let unrelated = [
            try row(-301), try row(1), try row(-2, account: "B"), try row(-2, name: "work"),
            try row(-2, override: ["sourceUploadID": "other"]), try row(-2, override: ["parentID": "other"])
        ]
        let rows = [start] + retries + unrelated
        var log = ClearedSyncIssueLog()
        log.archive([issue(selected)], at: Date(), account: "A", finder: rows)
        #expect(log.records.count == 1)
        #expect(log.keys == Set(retries.map { issue($0).eventKey }))
        log.archive([issue(start)], at: Date(), account: "A", finder: rows)
        let saved = try JSONDecoder().decode(ClearedSyncIssueLog.self, from: JSONEncoder().encode(log))
        #expect(saved.records.map(\.name) == ["Untitled", "Work"])
        #expect(saved.keys.count == 8)
        #expect(!saved.keys.contains(issue(try row(0)).eventKey))
    }

    @Test func neverGroupsPayloadsConflictsRecoveryOrSuccess() throws {
        let changes: [[String: Any]] = [
            ["operation": "create"], ["operation": "delete"], ["state": "running"], ["state": "succeeded"],
            ["direction": "download"], ["done": 1], ["total": 2], ["retryKind": "upload"],
            ["itemID": "file"], ["sourceUploadID": ""], ["conflictItemID": "conflict"],
            ["issueKind": "warning"], ["message": MochiLanguage.refused + "\nRecovery checkpoint"],
            ["message": "HTTP 400"], ["resolvedBy": UUID().uuidString]
        ]
        for edit in changes {
            let job = try row(0, override: edit)
            #expect(job.refusedFolder == nil)
        }
    }

    @Test func argumentsAreNeverReinterpreted() {
        let name = "{1} %@ 100% 🎂.txt"
        let value: MochiMessage = "File \(name) on \(7)"
        #expect(value.key == "File {0} on {1}")
        #expect(value.render("({1}) {0}") == "(7) " + name)
    }
}
