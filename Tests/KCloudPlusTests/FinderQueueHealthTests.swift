import Foundation
import Testing
@testable import KCloudPlus

struct FinderQueueHealthTests {
    private func snapshot(_ count: Int = 0, key: Character = "1", uploads: Int = 0,
                          errors: Int = 0, repair: DirectoryRepairStatus.Kind? = nil) -> PendingReview {
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        return .init(inactive: [], pending: count, uploading: uploads, uploadErrors: errors, checkedAt: date,
                     repair: repair.map { .init(kind: $0, count: 208, checkedAt: date) },
                     membershipStamp: count == 0 ? nil : String(repeating: key, count: 32))
    }

    @Test func aCleanTransferHistoryStillRequiresPeriodicSystemChecks() {
        var q = FinderQueueHealth()
        #expect(q.nextProbe == 0 && !q.complete)
        q.accept(snapshot(), at: 100, active: false)
        #expect(q.complete && !q.warning)
        #expect(q.recentAndEmpty(at: 101))
        #expect(!q.recentAndEmpty(at: 115))
        #expect(q.nextProbe == 280)
        q.accept(snapshot(208, repair: .checking), at: 280, active: false)
        #expect(!q.complete && !q.warning)
        #expect(q.nextProbe == 300)
        q.accept(snapshot(208, repair: .insufficientEvidence), at: 300, active: false)
        #expect(q.canNotify && q.state == .blocked)
        #expect(q.detail.contains("凭据"))
        q.accept(snapshot(208, repair: .restored), at: 360, active: false)
        #expect(!q.complete && q.recoveredAt == nil)
        q.accept(snapshot(repair: .restored), at: 420, active: false)
        #expect(q.complete && q.recoveredAt != nil && q.recoveredFolders == 208)
    }

    @Test func delayedActivityLogCannotBeSuppressedByAnEarlierIdleCheck() {
        var q = FinderQueueHealth()
        q.accept(snapshot(), at: 1, active: false)
        #expect(!q.due(at: 2, historyReady: false, hasNewCandidates: true))
        #expect(q.due(at: 3, historyReady: true, hasNewCandidates: true))
        #expect(!q.due(at: 4, historyReady: true, hasNewCandidates: false))
        q.fail(at: 5)
        #expect(!q.due(at: 6, historyReady: true, hasNewCandidates: true))
        #expect(q.due(at: 20, historyReady: true, hasNewCandidates: true))
    }

    @Test func sameNumberOfDifferentTasksAndActiveUploadsDoNotStall() {
        var q = FinderQueueHealth()
        for t in stride(from: 0, through: 600, by: 60) {
            q.accept(snapshot(3, key: t % 120 == 0 ? "a" : "b"), at: Double(t), active: false)
            #expect(!q.warning)
        }
        for t in stride(from: 660, through: 960, by: 60) {
            q.accept(snapshot(3, uploads: 1), at: Double(t), active: false)
            #expect(!q.warning && !q.complete)
        }
        for t in stride(from: 1020, through: 1320, by: 60) {
            q.accept(snapshot(3), at: Double(t), active: true)
            #expect(!q.warning)
        }
    }

    @Test func staleSamplesAndSleepDoNotAccumulateWaitTime() {
        var q = FinderQueueHealth()
        q.accept(snapshot(3), at: 0, active: false)
        q.accept(snapshot(3), at: 3600, active: false)
        #expect(!q.warning)
        q.accept(snapshot(3), at: 3720, active: false)
        q.accept(snapshot(3), at: 3780, active: false)
        #expect(q.state == .stalled && q.canNotify)
        q.accept(snapshot(3, key: "2"), at: 3840, active: false)
        #expect(!q.warning)
        q.accept(snapshot(1, errors: 1), at: 3900, active: false)
        #expect(q.canNotify && q.state == .uploadError)
    }

    @Test func failedReadsNeverManufactureSuccessOrAuthorizeExit() {
        var q = FinderQueueHealth()
        q.accept(snapshot(), at: 10, active: false)
        q.fail(at: 11)
        #expect(!q.complete && !q.recentAndEmpty(at: 12) && !q.canNotify)
        #expect(q.nextProbe == 26)
        q.fail(at: 26)
        #expect(q.warning && !q.canNotify)
        q.fail(at: 56)
        #expect(q.canNotify && q.nextProbe == 116)
        for t in 120...140 { q.fail(at: Double(t)) }
        #expect(q.nextProbe == 440)
        q.accept(snapshot(1), at: 441, active: false)
        #expect(!q.complete && q.recoveredAt == nil)
        q.accept(snapshot(), at: 500, active: false)
        #expect(q.complete && q.recoveredAt != nil && q.failures == 0)
    }

    @Test func noFingerprintsOrUntrustedSnapshots() throws {
        var legacy = snapshot(4)
        legacy.membershipStamp = nil
        var q = FinderQueueHealth()
        for i in 1...8 { q.accept(legacy, at: Double(i * 60), active: false) }
        #expect(!q.warning && !q.complete)
        var invalid = snapshot(1)
        invalid.membershipStamp = "not a valid snapshot"
        #expect(!invalid.valid(for: []))
        #expect(!snapshot(repair: .insufficientEvidence).valid(for: []))
        #expect(snapshot(repair: .restored).valid(for: []))
        #expect(snapshot(1, repair: .insufficientEvidence).valid(for: []))
    }
}
