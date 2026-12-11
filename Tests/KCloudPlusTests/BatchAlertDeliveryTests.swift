import Foundation
import Testing
import UserNotifications
@testable import KCloudPlus

private actor NotificationProbe {
    private(set) var permissionRequests = 0
    private(set) var submissions: [String] = []
    private var permission: CheckedContinuation<Bool, Never>?
    private var receipt: CheckedContinuation<Void, Error>?

    func authorize() async -> Bool {
        permissionRequests += 1
        return await withCheckedContinuation { permission = $0 }
    }

    func allow() {
        permission?.resume(returning: true)
        permission = nil
    }

    func submit(_ identifier: String) async throws {
        submissions.append(identifier)
        try await withCheckedThrowingContinuation { receipt = $0 }
    }

    func finish(success: Bool) {
        if success { receipt?.resume() } else { receipt?.resume(throwing: CocoaError(.fileWriteUnknown)) }
        receipt = nil
    }
}

@MainActor
struct BatchAlertDeliveryTests {
    private func finishedBatch() -> UploadBatch {
        let date = Date()
        return UploadBatch(id: UUID(), origin: .app, target: "folder", targetName: "文件夹", began: date, updated: date,
                           items: [.init(id: UUID(), name: "file", result: .verified, date: date, detail: "", folderID: nil)])
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        for _ in 0..<300 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CocoaError(.userCancelled)
    }

    @Test func completionWaitsForAuthorizationAndReceiptAndIsRetriedAfterRestart() async throws {
        let domain = "test.mochimount.alert." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let probe = NotificationProbe()
        let client = BatchNotificationClient(authorize: { await probe.authorize() },
                                             submit: { try await probe.submit($0.identifier) })
        let alerts = BatchAlerts(defaults: defaults, notifications: client)
        let finished = finishedBatch(), account = "fixture"
        var active = finished
        active.items[0].result = .uploading
        alerts.configure(active, account: account, notify: true, awake: false)
        try await waitUntil { await probe.permissionRequests == 1 }
        alerts.update(account: account, batches: [finished], running: [], ready: true)
        for _ in 0..<5 { alerts.update(account: account, batches: [], running: [], ready: true) }
        #expect(alerts.rule(account, finished.id)?.completion != nil)
        #expect(await probe.submissions.isEmpty)
        await Task.yield()
        #expect(await probe.permissionRequests == 1)
        await probe.allow()
        try await waitUntil { await probe.submissions.count == 1 }
        #expect(alerts.rule(account, finished.id) != nil)
        for _ in 0..<5 { alerts.update(account: account, batches: [], running: [], ready: true) }
        await probe.finish(success: false)
        try await waitUntil { !alerts.feedback.isEmpty }
        #expect(await probe.submissions.count == 1)
        #expect(alerts.rule(account, finished.id)?.completion != nil)
        alerts.stop()

        let restored = BatchAlerts(defaults: defaults, notifications: client)
        restored.update(account: account, batches: [], running: [], ready: true)
        try await waitUntil { await probe.permissionRequests == 2 }
        await probe.allow()
        try await waitUntil { await probe.submissions.count == 2 }
        await probe.finish(success: true)
        try await waitUntil { restored.rule(account, finished.id) == nil }
        #expect(await probe.submissions == Array(repeating: "batch-" + finished.id.uuidString, count: 2))
        #expect(BatchAlerts(defaults: defaults, notifications: client).rule(account, finished.id) == nil)
    }

    @Test func disablingIssueNotificationsSelectsOnlyIssueRequests() {
        func request(_ id: String, _ payload: [String: Any]) -> UNNotificationRequest {
            let content = UNMutableNotificationContent()
            content.userInfo = payload
            return UNNotificationRequest(identifier: id, content: content, trigger: nil)
        }
        let batch = request("batch-123", ["batch": UUID().uuidString, "account": "one"])
        let issue = request("transfer-error", ["issue": "transfer-error", "account": "one"])
        let other = request("unrelated", [:])
        #expect(SyncIssueNotifications.issueIdentifiers(in: [batch, issue, other]) == [issue.identifier])
        #expect(SyncIssueNotifications.issueIdentifiers(in: [batch]).isEmpty)
    }
}
