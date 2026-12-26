import Foundation
import UserNotifications

@MainActor
final class SyncIssueNotifications: NSObject, UNUserNotificationCenterDelegate {
    var openBatch: ((String, UUID) -> Void)?
    private var center: UNUserNotificationCenter?
    private var openIssue: ((String, String) -> Void)?
    private var throttle = IssueNotificationThrottle()
    static let queueID = "mochi.finder.queue"
    private var notifiedQueueAccount: String?

    func updateQueue(_ queue: FinderQueueHealth, account: String) {
        guard let center else { return }
        if queue.complete || (notifiedQueueAccount != nil && notifiedQueueAccount != account) {
            center.removePendingNotificationRequests(withIdentifiers: [Self.queueID])
            center.removeDeliveredNotifications(withIdentifiers: [Self.queueID])
            notifiedQueueAccount = nil
        }
        guard queue.canNotify, notifiedQueueAccount != account,
              throttle.admits(Self.queueID, now: Date()) else { return }
        notifiedQueueAccount = account
        let content = UNMutableNotificationContent()
        content.title = queue.title
        content.body = tr("打开 MochiMount 的「同步问题」查看原因和处理进度。")
        content.userInfo = ["account": account, "issue": Self.queueID]
        center.add(UNNotificationRequest(identifier: Self.queueID, content: content, trigger: nil)) { _ in }
    }

    func install(openIssue: @escaping (String, String) -> Void) {
        self.openIssue = openIssue
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        center = .current()
        center?.delegate = self
    }

    func settingsText(enabled: Bool, requestPermission: Bool = false) async -> String {
        guard enabled else { return tr("已关闭") }
        guard let center else { return tr("请在完整应用中启用系统通知。") }
        do {
            var settings = await center.notificationSettings()
            if requestPermission, settings.authorizationStatus == .notDetermined {
                _ = try await center.requestAuthorization(options: [.alert])
                settings = await center.notificationSettings()
            }
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                if settings.alertSetting == .disabled && settings.notificationCenterSetting == .disabled {
                    return tr("请在 macOS 通知设置中允许提醒或通知中心。")
                }
                return tr("已允许系统通知")
            case .denied: return tr("macOS 已关闭 MochiMount 通知，可在系统设置中开启。")
            case .notDetermined: return tr("开启此项时，macOS 会询问是否允许通知。")
            @unknown default: return tr("请在 macOS 通知设置中查看授权。")
            }
        } catch { return tr("无法获取通知授权。请检查 macOS 通知设置。") }
    }

    private var pending: [String: SyncIssue] = [:]
    private var delivery: Task<Void, Never>?
    private var pendingAccount: String?

    /// Coalesce a Finder import into one notification. A retry that succeeded
    /// during the grace period needs no banner. Keep every open issue in the UI.
    func reconcile(_ issues: [SyncIssue], previous: Set<String>, account: String, silent: Bool) {
        guard center != nil else { return }
        if issues.isEmpty {
            cancelDelivery()
            // Batch confirmations have separate identifiers and must survive.
            center?.removePendingNotificationRequests(withIdentifiers: ["mochi.sync.issues"])
            center?.removeDeliveredNotifications(withIdentifiers: ["mochi.sync.issues"])
            return
        }
        if pendingAccount != account { cancelDelivery(); pendingAccount = account }
        let keeping = Set(pending.keys)
        pending.removeAll(keepingCapacity: true)
        for issue in issues {
            let group = issue.notificationGroup
            if keeping.contains(group) || (!silent && !previous.contains(group)) {
                pending[group] = issue
            }
        }
        guard !pending.isEmpty else { cancelDelivery(); return }
        guard delivery == nil else { return }
        delivery = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            self?.deliver(account: account)
        }
    }

    private func cancelDelivery() {
        delivery?.cancel()
        delivery = nil
        pending.removeAll()
        pendingAccount = nil
    }

    private func deliver(account: String) {
        guard account == pendingAccount, let center else { return }
        let now = Date()
        let fresh = pending.values.filter { throttle.admits($0.notificationGroup, now: now) }
        cancelDelivery()
        guard let issue = fresh.first(where: { $0.isAuthorization }) ??
                fresh.max(by: { $0.date < $1.date }) else { return }
        let content = UNMutableNotificationContent()
        content.title = fresh.count > 1 ? tr("MochiMount 有 \(fresh.count) 项同步问题") :
            (issue.isAuthorization ? tr("123 云盘授权需要处理") :
            (issue.canOpenConflict ? tr("MochiMount 已保留冲突副本") : tr("MochiMount 传输遇到问题")))
        content.body = tr("打开同步问题查看详情。")
        content.userInfo = ["account": account, "issue": issue.id]
        center.add(UNNotificationRequest(identifier: "mochi.sync.issues", content: content, trigger: nil)) { _ in }
    }

    func clear() {
        notifiedQueueAccount = nil
        cancelDelivery()
        throttle.reset()
        center?.removeAllPendingNotificationRequests()
        center?.removeAllDeliveredNotifications()
    }

    static func issueIdentifiers(in requests: [UNNotificationRequest]) -> [String] {
        requests.compactMap { request in
            request.content.userInfo["issue"] is String ? request.identifier : nil
        }
    }

    func clearIssues() {
        notifiedQueueAccount = nil
        cancelDelivery()
        throttle.reset()
        guard let center else { return }
        Task {
            let pending = await center.pendingNotificationRequests()
            center.removePendingNotificationRequests(withIdentifiers: Self.issueIdentifiers(in: pending))
            let delivered = await center.deliveredNotifications().map(\.request)
            center.removeDeliveredNotifications(withIdentifiers: Self.issueIdentifiers(in: delivered))
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // The active app already shows the issue count and the affected rows.
        completionHandler(notification.request.content.userInfo["issue"] == nil ? [.banner, .list] : [.list])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let payload = response.notification.request.content.userInfo
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier,
           let account = payload["account"] as? String, let issue = payload["issue"] as? String {
            Task { @MainActor in self.openIssue?(account, issue) }
        }
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier,
           let account = payload["account"] as? String, let raw = payload["batch"] as? String, let batch = UUID(uuidString: raw) {
            Task { @MainActor in self.openBatch?(account, batch) }
        }
        completionHandler()
    }
}
