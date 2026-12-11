import Foundation
import UserNotifications

@MainActor
final class SyncIssueNotifications: NSObject, UNUserNotificationCenterDelegate {
    var openBatch: ((String, UUID) -> Void)?
    private var center: UNUserNotificationCenter?
    private var openIssue: ((String, String) -> Void)?
    private var throttle = IssueNotificationThrottle()

    func install(openIssue: @escaping (String, String) -> Void) {
        self.openIssue = openIssue
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        center = .current()
        center?.delegate = self
    }

    func settingsText(enabled: Bool, requestPermission: Bool = false) async -> String {
        guard enabled else { return "已关闭" }
        guard let center else { return "请在完整应用中启用系统通知。" }
        do {
            var settings = await center.notificationSettings()
            if requestPermission, settings.authorizationStatus == .notDetermined {
                _ = try await center.requestAuthorization(options: [.alert])
                settings = await center.notificationSettings()
            }
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                if settings.alertSetting == .disabled && settings.notificationCenterSetting == .disabled {
                    return "请在 macOS 通知设置中允许提醒或通知中心。"
                }
                return "已允许系统通知"
            case .denied: return "macOS 已关闭 MochiMount 通知，可在系统设置中开启。"
            case .notDetermined: return "开启此项时，macOS 会询问是否允许通知。"
            @unknown default: return "请在 macOS 通知设置中查看授权。"
            }
        } catch { return "无法获取通知授权。请检查 macOS 通知设置。" }
    }

    func post(_ issue: SyncIssue, account: String) {
        guard let center, throttle.admits(issue.notificationGroup, now: Date()) else { return }
        let content = UNMutableNotificationContent()
        content.title = issue.isAuthorization ? "123 云盘授权需要处理" :
            (issue.canOpenConflict ? "MochiMount 已保留冲突副本" : "MochiMount 传输遇到问题")
        content.body = "打开同步问题查看详情。"
        content.userInfo = ["account": account, "issue": issue.id]
        center.add(UNNotificationRequest(identifier: issue.id, content: content, trigger: nil)) { _ in }
    }

    func clear() {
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
        completionHandler([.banner, .list])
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
