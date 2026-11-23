import Foundation
import Testing
@testable import KCloudPlus

struct FinderActivityPollTests {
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
}
