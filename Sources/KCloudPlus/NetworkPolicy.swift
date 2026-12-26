import Foundation
import Combine

enum NetworkMode: String, Codable, CaseIterable {
    case standard = "正常", saving = "低流量", battery = "低电量", foreground = "优先传输"
    func effective(automatic: Bool, expensive: Bool, lowPower: Bool) -> Self {
        guard automatic, self == .standard else { return self }
        return expensive ? .saving : lowPower ? .battery : .standard
    }
}

@MainActor final class NetworkPolicy: ObservableObject {
    static let shared = NetworkPolicy()
    static let limits = [0, 1, 2, 5, 10, 20, 50, 100]
    private let defaults = UserDefaults.standard
    @Published var mode: NetworkMode = .standard { didSet { defaults.set(mode.rawValue, forKey: "MochiMount.network") } }
    @Published var automatic = true { didSet { defaults.set(automatic, forKey: "MochiMount.automatic") } }
    @Published var privateMenu = false { didSet { defaults.set(privateMenu, forKey: "MochiMount.private") } }
    @Published var upload = 0 { didSet { defaults.set(upload, forKey: "MochiMount.uploadMbps") } }
    @Published var download = 0 { didSet { defaults.set(download, forKey: "MochiMount.downloadMbps") } }
    @Published var shortcut = false { didSet { defaults.set(shortcut, forKey: "MochiMount.searchKey") } }
    @Published private(set) var expensive = false
    @Published private(set) var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    @Published private(set) var online = true
    @Published var finishing = false
    @Published var shortcutIssue = ""
    @Published var foregroundBusy = false
    var effective: NetworkMode { mode.effective(automatic: automatic, expensive: expensive, lowPower: lowPower) }
    var deferBackground: Bool {
        !online || effective == .saving || effective == .battery || (effective == .foreground && foregroundBusy)
    }
    private var subscription: AnyCancellable?
    private init() {
        mode = NetworkMode(rawValue: defaults.string(forKey: "MochiMount.network") ?? "") ?? .standard
        automatic = defaults.object(forKey: "MochiMount.automatic") as? Bool ?? true
        privateMenu = defaults.bool(forKey: "MochiMount.private")
        shortcut = defaults.bool(forKey: "MochiMount.searchKey")
        upload = defaults.integer(forKey: "MochiMount.uploadMbps")
        download = defaults.integer(forKey: "MochiMount.downloadMbps")
        subscription = NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled }
    }
    func update(expensive: Bool, online: Bool) {
        if self.expensive != expensive { self.expensive = expensive }
        if self.online != online { self.online = online }
    }
}

/// Refill only after a page drains. A broken receipt cannot starve later pages.
struct ReceiptBackoff {
    private var attempts: [UUID: Int] = [:]
    private var eligible: [UUID: Date] = [:]
    mutating func sent(_ id: UUID, at now: Date) {
        let count = (attempts[id] ?? 0) + 1
        attempts[id] = count
        eligible[id] = count >= 4 ? .distantFuture : now.addingTimeInterval([30, 120, 600][count - 1])
    }
    func page(ids: [UUID], checks: [UUID: UploadCloudCheck], at now: Date) -> [UUID] {
        var seen = Set<UUID>()
        return Array(ids.filter { id in
            guard seen.insert(id).inserted, let c = checks[id], c.result == .unavailable,
                  c.failure == .transient, c.checkedAt > now.addingTimeInterval(-604800) else { return false }
            return (eligible[id] ?? .distantPast) <= now
        }.sorted { (attempts[$0] ?? 0) < (attempts[$1] ?? 0) }.prefix(12))
    }
}

extension CloudTransferItem {
    var awaitingReceipt: Bool { state == .running && transfersBytes && isUpload && totalBytes != nil && bytesDone >= (totalBytes ?? 0) }
    // These are the two read-back checkpoints, in the app and the provider.
    // Don't infer the menu bar state from a translated stage label.
    var readingBack: Bool {
        awaitingReceipt && (message == tr("已提交 · 正在回读云端内容…") ||
            message == tr("正在回读云端文件，核对 SHA-256。") ||
            message.contains("回读") || message.contains("校验"))
    }
    var stage: String {
        if state == .queued, let notBefore, notBefore > Date() {
            return (frozen == true ? tr("已锁定 · ") : tr("定时 · ")) + notBefore.formatted(date: .abbreviated, time: .shortened)
        }
        if awaitingReceipt {
            return readingBack ? tr("回读校验中") : tr("等待云端确认")
        }
        return TransferReadout.label(self)
    }
}
