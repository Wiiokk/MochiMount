import Foundation
import Testing
@testable import KCloudPlus

struct FinderActivityPollTests {
    @Test func pendingReviewRequiresConsistentCountsAndRequestedIdentities() throws {
        let a = UUID(), b = UUID()
        let report = PendingReview(inactive: [a], pending: 1, uploading: 1, uploadErrors: 0, checkedAt: Date())
        #expect(report.valid(for: [a, b]))
        #expect(!report.valid(for: [b]))
        #expect(!PendingReview(inactive: [a], pending: 4, uploading: -1, uploadErrors: 1, checkedAt: Date()).valid(for: [a]))
        #expect(!PendingReview(inactive: [a], pending: 0, uploading: 0, uploadErrors: 1, checkedAt: Date()).valid(for: [a]))
        var response = NativeBrokerReply()
        response.pendingReview = report
        let envelope = try JSONEncoder().encode(response)
        #expect(try JSONDecoder().decode(NativeBrokerReply.self, from: envelope).pendingReview == report)
    }

    @Test func oldNotesNeverDowngradeUploadsConflictsOrUnverifiedFolders() {
        let id = UUID(), now = Date(timeIntervalSince1970: 2_000_000)
        func candidate(_ op: String?, _ reason: String = "不能访问访达位置的本地索引。", age: TimeInterval = 100_000,
                       bytes: Bool = false, origin: Bool = false, retry: Bool = false, review: Bool = false,
                       auth: Bool = false, repaired: Date? = nil) -> FinderHistoryCandidate? {
            FinderHistoryCandidate(id: id, updated: now.addingTimeInterval(-age), operation: op, reason: reason,
                hasContent: bytes, hasSource: origin, canRetry: retry, needsReview: review,
                isAuthorization: auth, repaired: repaired, now: now)
        }
        let duplicate = "目标文件夹中已有同名项目，请先在访达核对文件名。"
        #expect(candidate("metadata") != nil)
        #expect(candidate("rename") != nil)
        #expect(candidate("createFolder", duplicate) != nil)
        #expect(candidate("createFolder", duplicate, origin: true) == nil)
        #expect(candidate("createFolder", "访达写入已暂停。") == nil)
        for operation in ["create", "modify", "delete", "move", "download", "unknown", nil] {
            #expect(candidate(operation) == nil)
        }
        #expect(candidate("metadata", age: 86_399) == nil)
        #expect(candidate("metadata", age: -600) == nil)
        #expect(candidate("metadata", age: 90_000) != candidate("metadata"))
        #expect(candidate("metadata", auth: true) == nil)
        #expect(candidate("metadata", auth: true, repaired: now.addingTimeInterval(-150_000)) == nil)
        #expect(candidate("metadata", auth: true, repaired: now.addingTimeInterval(200)) == nil)
        #expect(candidate("metadata", auth: true, repaired: now) != nil)
        #expect(candidate("metadata", retry: true) == nil)
        #expect(candidate("rename", review: true) == nil)
        #expect(candidate("rename", bytes: true) == nil)
        #expect(candidate("rename", origin: true) == nil)
    }

    @Test func clockRollbackDoesNotStrandAnIdlePoll() {
        var schedule = FinderActivityPollSchedule()
        func poll(_ t: TimeInterval) -> Bool {
            schedule.begin(at: Date(timeIntervalSince1970: t), notified: false, inFlight: false, uploading: false)
        }
        #expect(poll(10_000))
        #expect(!poll(10_002))
        #expect(poll(100))
        #expect(!poll(101))
        #expect(poll(115))
    }

    @Test func finderReportRejectsDamagedRowsBeforeUpdatingTheUI() throws {
        let id = UUID().uuidString
        let row = #"{"id":"\#(id)","name":"1.txt","done":3,"total":3,"state":"succeeded","started":123456000,"message":"","direction":"upload"}"#
        func parse(_ value: String) throws -> [FinderActivity] { try FinderActivity.snapshot(Data("[\(value)]".utf8)) }
        #expect(try parse("").isEmpty)
        #expect(try parse(row).count == 1)
        #expect(try parse(row.replacingOccurrences(of: #","direction":"upload""#, with: "")).count == 1)
        for damaged in [row + "," + row, row.replacingOccurrences(of: "upload", with: "sideways"),
                        row.replacingOccurrences(of: "123456000", with: "1e25"),
                        row.replacingOccurrences(of: #""done":3"#, with: #""done":-1"#),
                        row.replacingOccurrences(of: #""total":3"#, with: #""total":-1"#), "{}"] {
            #expect(throws: (any Error).self) { try parse(damaged) }
        }
    }

    @Test func shortUploadDuringIdleRequestWakesNextTick() {
        var schedule = FinderActivityPollSchedule()
        func poll(_ second: Double, notified: Bool = false, inFlight: Bool = false) -> Bool {
            schedule.begin(at: Date(timeIntervalSince1970: second), notified: notified, inFlight: inFlight, uploading: false)
        }
        #expect(poll(100))
        #expect(!poll(100.2, notified: true, inFlight: true))
        #expect(!poll(100.6))
        #expect(poll(101.2))
        #expect(!poll(102.4))
    }

    @Test func busyNotificationsCoalesceAndManualRefreshCanRunImmediately() {
        var schedule = FinderActivityPollSchedule()
        func poll(_ second: Double, notified: Bool = false) -> Bool {
            schedule.begin(at: Date(timeIntervalSince1970: second), notified: notified, inFlight: false, uploading: true)
        }
        #expect(poll(100))
        for step in 1...7 { #expect(!poll(100 + Double(step) / 10, notified: true)) }
        #expect(poll(100.81))
        schedule.requestRefresh()
        #expect(poll(100.82))
    }

    @Test func staleRunningTaskAndNotificationFloodCannotKeepLaunchingTheBroker() {
        var schedule = FinderActivityPollSchedule()
        var launches: [Int] = []
        for tick in 0..<720 {
            let uptime = Double(tick) / 2
            // A stale view refresh and a distributed notification every
            // half-second must not shorten the failure delay.
            schedule.requestRefresh(explicit: false)
            let now = Date(timeIntervalSince1970: 10_000 + uptime)
            if schedule.begin(at: now, notified: true, inFlight: false, uploading: true, uptime: uptime) {
                launches.append(Int(uptime))
                schedule.failed(at: uptime)
            }
        }
        #expect(launches == [0, 3, 11, 26, 56, 116, 176, 236, 296, 356])
        #expect(schedule.failures == 5)
    }

    @Test func delayStartsAtFailureAndSurvivesWallClockChanges() {
        var schedule = FinderActivityPollSchedule()
        func poll(_ seconds: TimeInterval, wall: TimeInterval, uploading: Bool = false) -> Bool {
            schedule.begin(at: Date(timeIntervalSince1970: wall), notified: false,
                           inFlight: false, uploading: uploading, uptime: seconds)
        }
        #expect(poll(0, wall: 1_000))
        schedule.failed(at: 20)
        #expect(!poll(22.99, wall: 200_000))
        #expect(poll(23, wall: 10))
        schedule.failed(at: 23.5)
        #expect(!poll(31.49, wall: 1, uploading: true))
        #expect(poll(31.5, wall: 100, uploading: true))
        schedule.succeeded()
        #expect(schedule.failures == 0)
        #expect(!poll(32, wall: 100.5, uploading: true))
        #expect(poll(32.5, wall: 101, uploading: true))
        schedule.failed(at: 33)
        #expect(!poll(35.99, wall: 105))
        #expect(poll(36, wall: 106))
        schedule.succeeded()
        #expect(!poll(50.9, wall: 120.9))
        #expect(poll(51, wall: 121))
    }

    @Test func explicitRetryDuringFailureIsCoalescedAndDoesNotResetTheLadder() {
        var schedule = FinderActivityPollSchedule()
        func poll(_ t: TimeInterval, busy: Bool = false) -> Bool {
            schedule.begin(at: Date(timeIntervalSince1970: t), notified: true,
                           inFlight: busy, uploading: true, uptime: t)
        }
        #expect(poll(100))
        schedule.failed(at: 100)
        #expect(!poll(101))
        schedule.requestRefresh()
        #expect(poll(101))
        schedule.requestRefresh()
        schedule.requestRefresh()
        #expect(!poll(101.1, busy: true))
        schedule.failed(at: 102)
        schedule.requestRefresh(explicit: false)
        #expect(poll(102.1))
        schedule.failed(at: 103)
        #expect(!poll(117.99))
        #expect(poll(118))
        schedule.failed(at: 118)
        // Switching accounts discards any outstanding deadline and streak.
        schedule = FinderActivityPollSchedule()
        #expect(poll(118.1))
        schedule.failed(at: 118.5)
        #expect(!poll(121.49))
        #expect(poll(121.5))
    }
}
