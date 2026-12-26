import SwiftUI
import Foundation
import IOKit.ps
import UserNotifications

struct BatchAlertRule: Codable, Equatable {
    let batchID: UUID
    let members: Set<UUID>
    var notify: Bool
    var awake: Bool
    var completion: BatchCompletionNotice?

    func results(in batch: UploadBatch) -> [UploadBatch.Result]? {
        let selected = batch.items.filter { members.contains($0.id) }
        guard batch.id == batchID, selected.count == members.count,
              !selected.isEmpty, selected.allSatisfy({ !$0.result.inProgress }) else { return nil }
        return selected.map(\.result)
    }
}

struct BatchCompletionNotice: Codable, Equatable {
    let title: String
    let body: String

    init(batch: UploadBatch, results: [UploadBatch.Result]?) {
        let unknown = results?.contains(.unknown) ?? true
        title = (unknown ? tr("上传批次待核实 · ") : tr("上传批次结束 · ")) + batch.targetName
        if let results {
            let counts = Dictionary(grouping: results, by: { $0 }).map { tr("\($0.value.count) 项\($0.key.title)") }.sorted()
            body = counts.joined(separator: tr(" · "))
        } else { body = tr("部分任务已移除或替换，请在批次详情查看结果。") }
    }
}

struct BatchNotificationClient {
    var authorize: () async throws -> Bool
    var submit: (UNNotificationRequest) async throws -> Void

    static let system = Self(authorize: {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return false }
        return try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
    }, submit: { request in
        let center = UNUserNotificationCenter.current()
        // On relaunch a persisted completion may already have reached Notification Center.
        if await center.deliveredNotifications().contains(where: { $0.request.identifier == request.identifier }) { return }
        if await center.pendingNotificationRequests().contains(where: { $0.identifier == request.identifier }) { return }
        try await center.add(request)
    })
}

@MainActor
final class BatchAlerts: ObservableObject {
    @Published private var rules: [String: [UUID: BatchAlertRule]]
    @Published private(set) var feedback = ""
    private let defaults: UserDefaults
    private let key = "MochiMount.batch-alert-rules.v1"
    private var assertion: NSObjectProtocol?
    private var lastPowerCheck = Date.distantPast
    private var pluggedIn = false

    private struct DeliveryKey: Hashable { let account: String; let batch: UUID }
    private let notifications: BatchNotificationClient
    private var authorization: Task<Bool, Error>?
    private var deliveries: [DeliveryKey: Task<Void, Never>] = [:]
    private var retryAfter: [DeliveryKey: Date] = [:]
    private var activeAccount: String?
    private let permissionMessage = tr("系统通知已关闭，可在系统设置中允许 MochiMount 通知。")

    init(defaults: UserDefaults = .standard, notifications: BatchNotificationClient = .system) {
        self.defaults = defaults
        self.notifications = notifications
        rules = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([String: [UUID: BatchAlertRule]].self, from: $0) } ?? [:]
    }
    func rule(_ account: String?, _ id: UUID) -> BatchAlertRule? { account.flatMap { rules[$0]?[id] } }
    func retainedBatchIDs(_ account: String) -> Set<UUID> { Set((rules[account] ?? [:]).keys) }

    func configure(_ batch: UploadBatch, account: String?, notify: Bool, awake: Bool) {
        guard let account else { return }
        var rule = self.rule(account, batch.id) ?? BatchAlertRule(batchID: batch.id, members: Set(batch.items.map(\.id)), notify: false, awake: false)
        let ask = !rule.notify && notify
        rule.notify = notify; rule.awake = awake
        let target = DeliveryKey(account: account, batch: batch.id)
        if !notify {
            deliveries.removeValue(forKey: target)?.cancel()
            retryAfter.removeValue(forKey: target)
            rule.completion = nil
        }
        rules[account, default: [:]][batch.id] = notify || awake ? rule : nil
        save()
        if ask {
            Task {
                do {
                    let allowed = try await authorized()
                    feedback = allowed ? "" : permissionMessage
                } catch { feedback = error.localizedDescription }
            }
        }
    }
    func update(account: String?, batches: [UploadBatch], running: Set<UUID>, ready: Bool) {
        if activeAccount != account {
            cancelDeliveries()
            activeAccount = account
        }
        guard let account, let active = rules[account], !active.isEmpty else { endAssertion(); return }
        var keepAwake = false
        for (id, rule) in active {
            let target = DeliveryKey(account: account, batch: id)
            if let completion = rule.completion {
                deliver(completion, to: target)
                continue
            }
            guard let batch = batches.first(where: { $0.id == id }) else { continue }
            let results = rule.results(in: batch)
            let remaining = batch.items.filter { rule.members.contains($0.id) }
            let replaced = remaining.count != rule.members.count && !remaining.contains { $0.result.inProgress }
            if results != nil || replaced {
                if rule.notify {
                    let completion = BatchCompletionNotice(batch: batch, results: results)
                    rules[account]?[id]?.completion = completion
                    save()
                    deliver(completion, to: target)
                } else {
                    rules[account]?[id] = nil
                    save()
                }
            } else if rule.awake && ready && !running.isDisjoint(with: rule.members) {
                keepAwake = true
            }
        }
        guard keepAwake else { endAssertion(); return }
        if Date().timeIntervalSince(lastPowerCheck) >= 3 {
            lastPowerCheck = Date()
            let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
            pluggedIn = (IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?) == kIOPSACPowerValue
        }
        if pluggedIn {
            if assertion == nil {
                assertion = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled], reason: tr("MochiMount 正在传输所选批次"))
            }
        } else { endAssertion() }
    }
    func stop() { cancelDeliveries(); endAssertion() }
    private func endAssertion() {
        if let assertion { ProcessInfo.processInfo.endActivity(assertion); self.assertion = nil }
    }
    private func save() { if let bytes = try? JSONEncoder().encode(rules) { defaults.set(bytes, forKey: key) } }

    private func authorized() async throws -> Bool {
        if let authorization { return try await authorization.value }
        let request = Task { try await notifications.authorize() }
        authorization = request
        defer { authorization = nil }
        return try await request.value
    }

    private func cancelDeliveries() {
        for task in deliveries.values { task.cancel() }
        deliveries.removeAll()
        retryAfter.removeAll()
    }

    private func deliver(_ completion: BatchCompletionNotice, to target: DeliveryKey) {
        guard deliveries[target] == nil, (retryAfter[target] ?? .distantPast) <= Date() else { return }
        deliveries[target] = Task {
            defer { if !Task.isCancelled { deliveries.removeValue(forKey: target) } }
            do {
                let allowed = try await authorized()
                try Task.checkCancellation()
                guard rules[target.account]?[target.batch]?.completion == completion else { return }
                guard allowed else {
                    feedback = permissionMessage
                    retryAfter[target] = Date().addingTimeInterval(60)
                    return
                }
                let content = UNMutableNotificationContent()
                content.title = completion.title
                content.body = completion.body
                content.userInfo = ["account": target.account, "batch": target.batch.uuidString]
                let request = UNNotificationRequest(identifier: "batch-" + target.batch.uuidString, content: content, trigger: nil)
                try await notifications.submit(request)
                try Task.checkCancellation()
                guard rules[target.account]?[target.batch]?.completion == completion else { return }
                retryAfter.removeValue(forKey: target)
                feedback = ""
                rules[target.account]?[target.batch] = nil
                save()
            } catch {
                guard !Task.isCancelled else { return }
                feedback = tr("提醒暂未送达，稍后将重试。") + error.localizedDescription
                retryAfter[target] = Date().addingTimeInterval(60)
            }
        }
    }

}

@MainActor
struct BatchAlertControls: View {
    @ObservedObject var alerts: BatchAlerts
    let batch: UploadBatch
    let account: String?
    var body: some View {
        let rule = alerts.rule(account, batch.id)
        VStack(alignment: .leading, spacing: 6) {
            if batch.pendingCount > 0 {
                HStack(spacing: 14) {
                    Toggle(tr("完成时提醒"), isOn: Binding(get: { rule?.notify == true }, set: {
                        alerts.configure(batch, account: account, notify: $0, awake: rule?.awake == true)
                    }))
                    Toggle(tr("接电传输时保持唤醒"), isOn: Binding(get: { rule?.awake == true }, set: {
                        alerts.configure(batch, account: account, notify: rule?.notify == true, awake: $0)
                    }))
                }.toggleStyle(.checkbox)
            }
            if rule != nil, batch.origin == .finder {
                Text(tr("仅跟踪开启时的 \(rule?.members.count ?? 0) 个访达项目。")).font(.caption).foregroundStyle(.secondary)
            }
            if !alerts.feedback.isEmpty { Text(alerts.feedback).font(.caption).foregroundStyle(.secondary) }
        }.padding(.horizontal, 14).padding(.vertical, 8)
    }
}
