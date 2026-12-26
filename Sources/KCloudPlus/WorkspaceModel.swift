import AppKit
import Combine
import Foundation

struct CloudRemoteEntry: Identifiable, Equatable {
    let remote: DAVEntry
    var id: String { remote.url.absoluteString }
    var name: String { remote.name }
    var isDirectory: Bool { remote.isDirectory }
    var size: Int64? { remote.size }
    var modified: Date? { remote.modifiedAt }
    var created: Date? { remote.createdAt }
}

struct CloudBreadcrumb: Identifiable, Equatable {
    let url: URL
    let name: String
    var id: String { url.absoluteString }
}

enum CloudTransferState: String, Codable {
    case queued, running, paused, succeeded, failed, cancelled

    var isTerminal: Bool { self == .succeeded || self == .failed || self == .cancelled }
}

struct CloudTransferItem: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var bytesDone: Int64 = 0
    var totalBytes: Int64?
    var state: CloudTransferState = .queued
    var message = ""
    var notBefore: Date? = nil
    var frozen: Bool? = nil
    var priority: Int? = nil
    var date = Date()
    var isFinder = false
    var direction: String?
    var isUpload: Bool { direction != "download" }
    var speedBytesPerSecond: Double?
    var estimatedSecondsRemaining: Double?
    var uploadConfirmation: UploadConfirmation?
    fileprivate var canStop = false
    var canPause: Bool { !isFinder && (state == .queued || (state == .running && canStop && (isUpload || downloadEntry != nil))) }
    var canResume: Bool { !isFinder && state == .paused && (isUpload || downloadEntry != nil) }
    var canCancel: Bool { (state == .running && canStop) || (!isFinder && (state == .queued || state == .paused)) }
    var canRetry: Bool { !isFinder && sourceWithdrawn != true && (isUpload || downloadEntry != nil) && (state == .failed || state == .cancelled) }
    var canRemoveRecord: Bool { state.isTerminal }

    // Measured rates and running task handles are valid only in this process and attempt.
    private enum CodingKeys: String, CodingKey {
        case id, name, bytesDone, totalBytes, state, message, date, isFinder, direction, attempt, bookmark, file, directory, account
        case downloadEntry, pinAfterDownload, uploadConfirmation, finalUploadURL, sourceWithdrawn
        case interruptedUpload, recoveryCount, retryAfter, uploadBatchID, notBefore, frozen, priority
    }
    fileprivate var attempt: UUID?
    fileprivate var bookmark: Data?
    fileprivate var file: URL?
    fileprivate var directory: URL?
    fileprivate var downloadEntry: DAVEntry?
    fileprivate var pinAfterDownload: Bool?
    fileprivate var finalUploadURL: URL?
    fileprivate var sourceWithdrawn: Bool?
    fileprivate var interruptedUpload: InterruptedUpload?
    fileprivate var recoveryCount: Int?
    var validRetryCount: Bool { (0...4).contains(recoveryCount ?? 0) }
    fileprivate var retryAfter: Date?
    fileprivate var uploadBatchID: UUID?
    fileprivate var account: String
    fileprivate var itemID: String?
    fileprivate var parentID: String?
    fileprivate var conflictItemID: String?
    fileprivate var issueKind: String?
    fileprivate var retryKind: String?
    fileprivate var resolvedBy: UUID?
    var recoveredFailure: Bool { state == .failed && resolvedBy != nil && !needsFileReview }
    var operation: String?
    fileprivate var sourceUploadID: String?

    // Finder records all writes with direction "upload", including MKCOL,
    // DELETE and metadata-only writes. Only a payload can earn a receipt.
    var transfersBytes: Bool {
        switch operation {
        case "createFolder", "delete", "metadata": false
        case "move", "rename": uploadConfirmation != nil || (totalBytes ?? 0) > 0
        default: true
        }
    }

    var operationTitle: String {
        switch operation {
        case "createFolder": tr("新建文件夹")
        case "delete": tr("删除")
        case "move": tr("移动")
        case "rename": tr("改名")
        case "metadata": tr("更新文件信息")
        default: isUpload ? tr("上传") : tr("下载")
        }
    }

    var operationSymbol: String {
        switch operation {
        case "createFolder": "folder.badge.plus"
        case "delete": "trash"
        case "move": "folder"
        case "rename": "pencil"
        case "metadata": "tag"
        default: isUpload ? "arrow.up.right" : "arrow.down.left"
        }
    }
    var operationMark: String {
        switch operation {
        case "createFolder": tr("新建")
        case "metadata": tr("信息")
        default: operationTitle
        }
    }
    fileprivate var parentName: String?
    fileprivate var activityDate: Date?

    var authorizationBlocked: Bool {
        issueKind == "authorization" || (state == .failed &&
            (message.contains("HTTP 401") || message.hasPrefix("访达授权已失效") ||
             message.hasPrefix("钥匙串当前不允许此版本读取授权") ||
             message == MochiLanguage.label(MochiLanguage.inaccessibleKeychain)))
    }

    fileprivate func historyCandidate(repaired: Date?, now: Date) -> FinderHistoryCandidate? {
        guard isFinder, state == .failed, resolvedBy == nil, isUpload,
              issueKind == nil || issueKind == "failed" || issueKind == "authorization" else { return nil }
        return FinderHistoryCandidate(id: id, updated: max(date, activityDate ?? date), operation: operation,
            reason: message, hasContent: transfersBytes || bytesDone != 0 || (totalBytes ?? 0) != 0 || uploadConfirmation != nil,
            hasSource: sourceUploadID != nil, canRetry: retryKind != nil, needsReview: needsFileReview,
            isAuthorization: authorizationBlocked, repaired: repaired, now: now)
    }

    func failureExplanation(repaired: Date?) -> String {
        if authorizationBlocked, let repaired, max(date, activityDate ?? date) <= repaired {
            return tr("当时未能通过授权，之后已重新验证。请核对本次操作结果。")
        }
        if isFinder, message == MochiLanguage.refused {
            return isFolderTransfer
                ? tr("当时写入受保护，未能确认文件夹创建成功。请核对本机原件和云端目录。")
                : tr("当时写入受保护，操作未完成。当前保护状态请查看“最近删除”。")
        }
        return message.isEmpty ? tr("传输未能完成。") : MochiLanguage.label(message)
    }
    var hasConflictCopy: Bool { conflictItemID != nil || issueKind == "conflictCopy" }
    var needsFileReview: Bool { hasConflictCopy || issueKind == "warning" }
    var reviewTitle: String? {
        if hasConflictCopy { return tr("已保留冲突副本") }
        return issueKind == "warning" ? tr("备份待核对") : nil
    }

    fileprivate var issueEventKey: String {
        "transfer:" + id.uuidString + (attempt.map { ":" + $0.uuidString } ?? "")
    }

    fileprivate var finalFinderUploadID: String? {
        guard isFinder, direction == "upload", state == .succeeded else { return nil }
        let legacy = ["create", "modify", "move", "rename"].contains(operation ?? "") || conflictItemID != nil
        guard uploadConfirmation != nil || (legacy && totalBytes == bytesDone) else { return nil }
        return conflictItemID ?? itemID
    }

    var isFolderTransfer: Bool { operation == "createFolder" }

    /// A journal entry can include a recovery checkpoint after the error
    /// message. Only the exact, pre-write refusal is safe to fold into a
    /// manually cleared group. Keep this key independent of display language.
    var refusedFolder: SyncIssue.FolderAttempt? {
        guard isFinder, direction == "upload", isFolderTransfer, state == .failed,
              issueKind == "failed", itemID == nil, resolvedBy == nil, retryKind == nil,
              bytesDone == 0, (totalBytes ?? 0) == 0, uploadConfirmation == nil,
              !needsFileReview, let parentID, !parentID.isEmpty,
              let sourceUploadID, !sourceUploadID.isEmpty,
              message == MochiLanguage.refused
        else { return nil }
        return .init(parent: parentID, source: sourceUploadID)
    }

    var canCheckUpload: Bool {
        transfersBytes && isUpload && state == .succeeded && (uploadConfirmation?.bytes ?? totalBytes) != nil &&
            (isFinder ? finalFinderUploadID != nil : (finalUploadURL != nil || directory != nil))
    }
}

struct RecentUpload: Identifiable, Codable, Equatable {
    let id: UUID
    let name: String
    let date: Date
    let bytes: Int64
    let confirmation: UploadConfirmation?
    fileprivate var finderItem: String?
    fileprivate var remote: URL?
    var isFinder: Bool { finderItem != nil }
}

struct FinderActivity: Decodable {
    let id: UUID
    let name: String
    let done: Int64
    let total: Int64?
    let state: CloudTransferState
    let message: String
    let started: Double
    let direction: String?
    let cancellable: Bool?
    let itemID: String?
    let parentID: String?
    let conflictItemID: String?
    let issueKind: String?
    let retryKind: String?
    let resolvedBy: UUID?
    let operation: String?
    let sourceUploadID: String?
    let uploadConfirmation: UploadConfirmation?
    let parentName: String?
    let updated: Double?

    func transfer(account key: String) -> CloudTransferItem {
        CloudTransferItem(id: id, name: name, bytesDone: max(0, done), totalBytes: total.flatMap { $0 >= 0 ? $0 : nil }, state: state,
                          message: operation == "delete" && message == MochiLanguage.refused
                            ? tr("当时的删除操作被拦截，原件已保留。当前保护状态请查看“最近删除”。") : message,
                          date: Date(timeIntervalSince1970: started / 1000),
                          isFinder: true, direction: direction, uploadConfirmation: uploadConfirmation,
                          canStop: cancellable == true && direction == "download",
                          account: key, itemID: itemID, parentID: parentID, conflictItemID: conflictItemID,
                          issueKind: issueKind, retryKind: retryKind,
                          resolvedBy: resolvedBy, operation: operation, sourceUploadID: sourceUploadID, parentName: parentName,
                          activityDate: updated.map { Date(timeIntervalSince1970: $0 / 1000) })
    }

    static func snapshot(_ bytes: Data) throws -> [Self] {
        let rows = try JSONDecoder().decode([Self].self, from: bytes)
        var ids = Set<UUID>()
        func validDate(_ value: Double) -> Bool { value.isFinite && value >= 0 && value < 253_402_300_800_000 }
        for row in rows {
            guard ids.insert(row.id).inserted, validDate(row.started), row.updated.map(validDate) != false,
                  row.done >= 0, (row.total ?? 0) >= 0,
                  row.direction == nil || row.direction == "upload" || row.direction == "download" else {
                throw CloudFailure(tr("访达传输记录不完整。"))
            }
        }
        return rows
    }
}

extension ClearedSyncIssueLog {
    mutating func archive(_ current: [SyncIssue], at date: Date, account: String, finder: [CloudTransferItem]) {
        // Keep one searchable record for each explicitly selected name.
        // Archive the IDs of its earlier refused retries in the same atomic
        // write. Do not persist a source/name rule that could hide future work.
        for issue in current {
            guard let attempt = issue.folderAttempt else { continue }
            for row in finder where row.account == account {
                guard let other = row.refusedFolder,
                      attempt.includesEarlierRetry(other, name: issue.name, otherName: row.name,
                                                   date: issue.date, otherDate: row.date) else { continue }
                previousKeys.insert(row.issueEventKey)
            }
        }
        insert(current.map { ClearedSyncIssue($0, clearedAt: date) })
    }
}

private struct TransferSampleKey: Hashable {
    let account: String
    let id: UUID
    let started: Date
    let attempt: UUID?
    let finder: Bool
    let upload: Bool

    init(_ item: CloudTransferItem) {
        account = item.account
        id = item.id
        started = item.date
        attempt = item.attempt
        finder = item.isFinder
        upload = item.isUpload
    }
}

struct TransferRateMeter {
    private static let staleAfter: TimeInterval = 5
    private var baselineBytes: Int64
    private var baselineTime: TimeInterval
    private var lastBytes: Int64
    private var lastAdvance: TimeInterval
    private var rate: Double?

    init(bytes: Int64, at time: TimeInterval) {
        baselineBytes = bytes
        baselineTime = time
        lastBytes = bytes
        lastAdvance = time
    }

    mutating func observe(bytes: Int64, at now: TimeInterval) {
        guard bytes != lastBytes else { return }
        guard bytes > lastBytes, now >= lastAdvance, now - lastAdvance < Self.staleAfter else {
            self = Self(bytes: bytes, at: now)
            return
        }
        lastBytes = bytes
        lastAdvance = now
        let elapsed = now - baselineTime
        guard elapsed >= 0.8 else { return }
        let recentRate = Double(bytes - baselineBytes) / elapsed
        let weight = 1 - exp(-elapsed / 2.5)
        rate = rate.map { $0 + weight * (recentRate - $0) } ?? recentRate
        baselineBytes = bytes
        baselineTime = now
    }

    func estimates(total: Int64?, at now: TimeInterval) -> (speed: Double?, remaining: Double?) {
        guard let rate, rate > 0, rate.isFinite, now >= lastAdvance, now - lastAdvance < Self.staleAfter,
              total.map({ $0 > lastBytes }) ?? true else { return (nil, nil) }
        return (rate, total.map { Double($0 - lastBytes) / rate })
    }
}

struct TransferRateHistory {
    private struct Sample {
        let second: Int
        let upload: Double?
        let download: Double?
    }
    private var samples: [Sample] = []
    private var observedBytes: [TransferSampleKey: Int64] = [:]
    private static let capacity = 30

    /// Record only observed running rates. Missing seconds are rendered as gaps.
    /// After the last transfer, one expiration update clears the chart without idle redraws.
    mutating func sample(jobs: [CloudTransferItem], at now: TimeInterval) -> Bool {
        let second = Int(now.rounded(.down))
        guard samples.last?.second != second else { return false }
        let active = jobs.filter { $0.state == .running }
        guard !active.isEmpty else {
            observedBytes.removeAll(keepingCapacity: true)
            guard let last = samples.last, second - last.second >= Self.capacity else { return false }
            samples.removeAll()
            return true
        }
        var up: Double?, down: Double?
        var currentBytes: [TransferSampleKey: Int64] = [:]
        for item in active {
            let key = TransferSampleKey(item)
            currentBytes[key] = item.bytesDone
            guard let speed = item.speedBytesPerSecond, speed.isFinite, speed > 0,
                  observedBytes[key].map({ item.bytesDone > $0 }) ?? true else { continue }
            if item.isUpload { up = (up ?? 0) + speed }
            else { down = (down ?? 0) + speed }
        }
        observedBytes = currentBytes
        let hadRates = samples.contains { $0.upload != nil || $0.download != nil }
        samples.removeAll { second - $0.second >= Self.capacity }
        samples.append(Sample(second: second, upload: up, download: down))
        return hadRates || up != nil || down != nil
    }

    func values(upload: Bool, at now: TimeInterval) -> [Double?] {
        let second = Int(now.rounded(.down))
        guard let first = samples.first, let last = samples.last,
              second >= first.second, second - last.second < Self.capacity else { return [] }
        let start = max(first.second, second - Self.capacity + 1)
        var values = [Double?](repeating: nil, count: second - start + 1)
        for point in samples where point.second >= start && point.second <= second {
            values[point.second - start] = upload ? point.upload : point.download
        }
        return values
    }
}

struct FinderActivityPollSchedule {
    private var next = Date.distantPast
    private var nextNotification = Date.distantPast
    private var lastPoll = Date.distantPast
    private static let retryDelays: [TimeInterval] = [3, 8, 15, 30, 60]
    private(set) var failures = 0
    private var retryAt: TimeInterval = 0
    private var explicitRefresh = false

    mutating func requestRefresh(explicit: Bool = true) {
        next = .distantPast
        // Coalesce requests that arrive while another read is running. A
        // view appearing cannot bypass a failure delay or consume a manual retry.
        if explicit { explicitRefresh = true }
    }

    mutating func failed(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        failures = min(failures + 1, Self.retryDelays.count)
        retryAt = uptime + Self.retryDelays[failures - 1]
    }

    mutating func succeeded() {
        failures = 0
        retryAt = 0
    }

    mutating func begin(at now: Date, notified: Bool, inFlight: Bool, uploading: Bool,
                        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        // A short upload can finish during an idle poll. Keep its wake-up for the next timer tick.
        if now < lastPoll { next = .distantPast }
        if notified { next = min(next, nextNotification) }
        // The last valid report may show a task as running indefinitely.
        // Back off from the end of each failed read, independent of that
        // stale task, the wall clock and distributed progress notifications.
        guard !inFlight, explicitRefresh || (failures > 0 ? uptime >= retryAt : now >= next) else { return false }
        explicitRefresh = false
        lastPoll = now
        nextNotification = now.addingTimeInterval(0.8)
        next = now.addingTimeInterval(uploading ? 1 : 15)
        return true
    }
}

@MainActor
final class WorkspaceModel: ObservableObject {
    let cache = CacheShelf()
    @Published private(set) var entries: [CloudRemoteEntry] = []
    @Published private(set) var breadcrumbs: [CloudBreadcrumb] = []
    @Published private(set) var isListing = false
    @Published private(set) var listingMessage = ""
    @Published private(set) var listingConfirmed = false
    @Published private(set) var openCapacitySummary = ""
    @Published private(set) var openCapacityBusy = false
    @Published private(set) var usedBytes: Int64?
    @Published private(set) var availableBytes: Int64?
    @Published private(set) var jobs: [CloudTransferItem] = []
    @Published private(set) var syncIssues: [SyncIssue] = []
    var activeIssueCount: Int { syncIssues.lazy.filter { !$0.isHistorical }.count }
    private var pastFinderFailures = Set<FinderHistoryCandidate>()
    @Published private(set) var finderQueue = FinderQueueHealth()
    @Published private(set) var checkingFinderQueue = false
    var lastPendingReview: PendingReview? { finderQueue.report }
    private var reviewCandidates = Set<FinderHistoryCandidate>()
    private var reviewedSnapshot = Set<FinderHistoryCandidate>()
    private var pendingIssueProbe: Task<Void, Never>?
    @Published private(set) var clearedSyncIssues: [ClearedSyncIssue] = []
    @Published var selectedIssueID: String?
    @Published private(set) var issueActionMessage = ""
    @Published private(set) var notificationStatusText = tr("已关闭")
    @Published private(set) var finderDiskUsage: CacheDiskUsage?
    @Published private(set) var appDiskUsage: CacheDiskUsage?
    @Published private(set) var cacheUsageBusy = false
    @Published private(set) var cacheUsageMessage = ""
    var combinedCacheUsage: CacheDiskUsage? {
        CacheDiskUsage.combined(app: appDiskUsage, finder: finderDiskUsage, finderEnabled: cloud.nativeFinderEnabled)
    }
    @Published private(set) var recentUploads: [RecentUpload] = []
    @Published private(set) var uploadCopyStatus: [UUID: UploadCopyResult] = [:]
    @Published private(set) var uploadCopiesBusy = false
    @Published private(set) var releasingUploadCopies = false
    @Published private(set) var uploadCopySummary = ""
    @Published private(set) var cloudUploadChecks: [UUID: UploadCloudCheck] = [:]
    @Published private(set) var checkingUploadIDs: Set<UUID> = []
    @Published var requestedTransferID: UUID?
    @Published private(set) var uploadBatches: [UploadBatch] = []
    @Published var requestedUploadBatchID: UUID?
    var failureNotificationsEnabled: Bool { cloud.issueNotificationsEnabled }
    @Published private var isMutating = false
    var busy: Bool { isListing || isMutating || cloud.isBusy }
    var hasWorkPreventingDetach: Bool {
        isMutating || preparingSnapshot || runner != nil || hasManagedWork || !unsettled.isEmpty ||
            !checkingUploadIDs.isEmpty || releasingUploadCopies || BackupCenter.shared.busy || DropPreflightPresenter.hasActiveDelivery
    }
    var hasManagedWork: Bool { !downloads.isEmpty || managed.contains { $0.state == .queued || $0.state == .running } }

    func cancelManagedForQuit() async { await prepareManagedForQuit(keepingUploads: false) }

    func prepareManagedForQuit(keepingUploads: Bool) async {
        preparingForQuit = true
        for index in managed.indices where managed[index].state == .queued && !keepingUploads {
            managed[index].state = .cancelled
            managed[index].message = tr("退出前已取消。")
        }
        let current = runner
        uploadStop = Stop.onQuit(existing: uploadStop, keepingUploads: keepingUploads)
        current?.cancel()
        let pendingDownloads = Array(downloads.keys)
        for key in pendingDownloads { requestDownloadStop(key, as: keepingUploads ? .pause : .cancel) }
        saveHistory(); publishJobs()
        await current?.value
        for key in pendingDownloads where downloads[key] != nil {
            await withCheckedContinuation { downloads[key]?.waiters.append($0) }
        }
        saveHistory()
    }

    var uploadRateHistory: [Double?] { rateHistory.values(upload: true, at: ProcessInfo.processInfo.systemUptime) }
    var downloadRateHistory: [Double?] { rateHistory.values(upload: false, at: ProcessInfo.processInfo.systemUptime) }
    var activeTransferCount: Int { jobs.filter { $0.state == .running }.count }
    var transferNotice: String? {
        if cloud.connectionHealth == .offline { return tr("网络离线") }
        return finderStatusStale ? tr("访达进度待更新") : nil
    }
    var activeUploadCount: Int { jobs.filter { $0.state == .running && $0.transfersBytes && $0.isUpload }.count }
    var activeDownloadCount: Int { jobs.filter { $0.state == .running && $0.transfersBytes && !$0.isUpload }.count }
    var currentProgress: Double? {
        let active = jobs.filter { $0.state == .running }
        guard !active.isEmpty, active.allSatisfy({ ($0.totalBytes ?? 0) > 0 }) else { return nil }
        let total = active.reduce(0.0) { $0 + Double($1.totalBytes ?? 0) }
        let done = active.reduce(0.0) { $0 + Double($1.bytesDone) }
        return min(1, done / total)
    }

    let batchAlerts = BatchAlerts()
    var batchAccount: String? { account }
    var finderReadyToExit: Bool {
        !cloud.nativeFinderEnabled || (finderReadFailures == 0 && (0..<15).contains(Date().timeIntervalSince(lastFinderContact)) &&
                                       cloud.connectionHealth == .healthy)
    }
    var deliveryAccount: String? { cloud.savedConnectionID }
    func deliveryReadCredentials(account: String) throws -> DAVAccessCredentials {
        guard account == cloud.savedConnectionID else { throw DAVFileError.stale }
        let c = try cloud.accessCredentials()
        guard c.connectionID == account, c.endpoint == cloud.savedProfile?.endpoint else { throw DAVFileError.stale }
        return c
    }
    var deliveryRoot: URL? { cloud.nativeFinderEnabled ? cloud.mountedPath.map { URL(fileURLWithPath: $0, isDirectory: true) } : nil }
    @Published private(set) var safetyReason: String?
    @Published private(set) var heldDirectoryChildren: Int?
    @Published private(set) var safetyChecked = false
    @Published private(set) var trafficToday = TrafficDay(date: Date())
    @Published private(set) var preparingSnapshot = false
    @Published private(set) var schedulingNote = ""
    private var safetyRefresh: Task<Void, Never>?
    private var lastSafetyCheck: TimeInterval?
    @Published private(set) var lastSafetyEnabled: Bool?

    func checkSafety(ifStale: Bool = false) async {
        guard let key = account else { return }
        let enabled = cloud.nativeFinderEnabled
        if let safetyRefresh {
            await safetyRefresh.value
            guard !Task.isCancelled, key == account else { return }
            if enabled != lastSafetyEnabled { await checkSafety() }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if ifStale, let lastSafetyCheck, enabled == lastSafetyEnabled, now - lastSafetyCheck < 15 { return }
        let refresh = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { self.safetyRefresh = nil } }
            var traffic = TrafficMeter.read(key).last.flatMap { Calendar.current.isDateInToday($0.date) ? $0 : nil }
                ?? TrafficDay(date: Calendar.current.startOfDay(for: Date()))
            if enabled {
                let rules = try? await NativeProviderHost.protectedTrash(account: key, .init(action: .checkHold))
                guard !Task.isCancelled, key == self.account, self.cloud.nativeFinderEnabled else { return }
                if self.safetyChecked != (rules != nil) { self.safetyChecked = rules != nil }
                if let rules, self.safetyReason != rules.globalWriteHold?.reason {
                    self.safetyReason = rules.globalWriteHold?.reason
                }
                if let rules {
                    let children = rules.safetyHold.flatMap { $0.event == .tree ? $0.count : nil }
                    if self.heldDirectoryChildren != children { self.heldDirectoryChildren = children }
                }
                if let info = try? await NativeProviderHost.library(account: key, includeIndex: false),
                   let day = info.traffic.last, Calendar.current.isDateInToday(day.date) { traffic.add(day) }
            }
            guard !Task.isCancelled, key == self.account, enabled == self.cloud.nativeFinderEnabled else { return }
            if !enabled {
                if self.safetyChecked { self.safetyChecked = false }
                if self.safetyReason != nil { self.safetyReason = nil }
                if self.heldDirectoryChildren != nil { self.heldDirectoryChildren = nil }
            }
            if self.trafficToday != traffic { self.trafficToday = traffic }
            self.lastSafetyCheck = ProcessInfo.processInfo.systemUptime
            if self.lastSafetyEnabled != enabled { self.lastSafetyEnabled = enabled }
        }
        safetyRefresh = refresh
        await refresh.value
    }

    var pendingEstimate: String? {
        let list = unsettled
        guard !list.isEmpty, list.allSatisfy({ $0.totalBytes != nil && ($0.notBefore ?? .distantPast) <= Date() }) else { return nil }
        let remaining = list.reduce(Int64(0)) {
            let bytesLeft = max(0, $1.totalBytes ?? 0) - max(0, $1.bytesDone)
            return min(.max / 2, $0 + min(.max / 2, max(0, bytesLeft)))
        }
        return QueuePlanning.estimate(remaining, speed: list.compactMap(\.speedBytesPerSecond).reduce(0,+))
    }
    private let cloud: CloudModel
    @Published private(set) var recoveryNotice = ""
    @Published private(set) var persistenceProblem = ""
    @Published private(set) var recordProblem = ""
    private let recordStore = WorkspaceRecordStore()
    var canRetryRecordSave: Bool { !recordStore.unsaved.isEmpty }
    private(set) var ledgerLocked = false
    private let historyFile: URL
    private let hiddenFinderFile: URL
    private let archivedIssueFile: URL
    private let recentUploadFile: URL
    private let uploadBatchFile: URL
    private let uploadCheckFile: URL
    private var checkHistory: [String: [UUID: UploadCloudCheck]] = [:]
    private var checkSession = UUID()
    private var previousHealth: ConnectionHealth = .idle
    private var receiptBackoff = ReceiptBackoff()
    private var nextRefill = Date.distantPast
    @Published var stalledTransfers = Set<UUID>()
    private var lastMotion: [UUID: (bytes: Int64, since: TimeInterval)] = [:]
    private var manuallyPaused = Set<UUID>()
    var hasPanelPause: Bool { !manuallyPaused.isEmpty }
    func togglePanelPause() {
        if !manuallyPaused.isEmpty {
            let ids = manuallyPaused
            manuallyPaused.removeAll()
            for item in jobs where ids.contains(item.id) && item.canResume { resume(item.id) }
        } else {
            let pending = jobs.filter { $0.canPause && !$0.awaitingReceipt }
            manuallyPaused = Set(pending.map(\.id))
            for item in pending { pause(item.id) }
        }
        objectWillChange.send()
    }
    func updateMotion(at now: TimeInterval) {
        let running = jobs.filter { $0.state == .running }
        var current: [UUID: (bytes: Int64, since: TimeInterval)] = [:]
        var stuck = Set<UUID>()
        for j in running {
            let old = lastMotion[j.id]
            let since = old?.bytes == j.bytesDone ? old?.since ?? now : now
            current[j.id] = (j.bytesDone, since)
            if now - since >= 180 { stuck.insert(j.id) }
        }
        if stalledTransfers != stuck { stalledTransfers = stuck }
        lastMotion = current
        if NetworkPolicy.shared.foregroundBusy != !running.isEmpty { NetworkPolicy.shared.foregroundBusy = !running.isEmpty }
    }
    var unsettled: [CloudTransferItem] { jobs.filter { $0.state == .running || $0.state == .queued } }
    var reviewIDs: [UUID] { reviewRows.map(\.0) }
    var reviewRows: [(UUID, String, UploadStatus)] {
        var seen = Set<UUID>()
        var rows: [(UUID, String, UploadStatus)] = []
        for job in jobs where job.canCheckUpload && seen.insert(job.id).inserted {
            if let status = uploadStatus(for: job), status.needsAttention {
                rows.append((job.id, job.name, status))
            }
        }
        for item in recentUploads where seen.insert(item.id).inserted {
            if let status = uploadStatus(for: item), status.needsAttention {
                rows.append((item.id, item.name, status))
            }
        }
        return rows
    }
    var pendingChecks: Bool { !checkingUploadIDs.isEmpty || !rechecks.isEmpty }

    private var rechecks: [UUID] = []
    private var nextAutoCheck = Date.distantPast
    private var archivedIssues: [String: ClearedSyncIssueLog] = [:]
    private var managedRecentUploads: [String: [RecentUpload]] = [:]
    private var uploadBatchHistory: [String: [UploadBatch]] = [:]
    private let notifications = SyncIssueNotifications()
    private var issueAction: Task<Void, Never>?
    private var cacheUsageTask: Task<Void, Never>?
    private var cacheUsageDate: Date?
    private var rescanAfterCurrent = false
    var cacheNeedsRefresh: Bool {
        guard let cacheUsageDate else { return true }
        let age = Date().timeIntervalSince(cacheUsageDate)
        return age < 0 || age >= 180
    }
    private var uploadCopiesRun = UUID()
    private var uploadCopiesTask: Task<Void, Never>?
    private var notificationSettingsTask: Task<Void, Never>?
    private var hiddenFinder: [String: Set<UUID>] = [:]
    private var account: String?
    private var managed: [CloudTransferItem] = []
    private var finder: [CloudTransferItem] = []
    private var runner: Task<Void, Never>?
    private var runningID: UUID?
    enum Stop {
        case pause, cancel, keepForRestart

        static func onQuit(existing: Self?, keepingUploads: Bool) -> Self {
            // Keeping the remaining queue must not undo a prior explicit stop.
            keepingUploads ? (existing ?? .keepForRestart) : .cancel
        }

        static func resolution(for error: Error, requested: Self?) -> Self? {
            if requested == .pause || requested == .cancel { return requested }
            return ManagedUpload.cause(error) is CancellationError ? (requested ?? .cancel) : nil
        }

        // Do not mark the live row terminal until the upload finishes cleanup.
        // Every save, including a late journal checkpoint, must honor the stop
        // if the process dies before cleanup completes. Never mask a confirmed MOVE.
        func checkpoint(_ rows: [CloudTransferItem], runningID: UUID?) -> [CloudTransferItem] {
            guard self != .keepForRestart, let runningID,
                  let index = rows.firstIndex(where: { $0.id == runningID }),
                  rows[index].state == .running, rows[index].isUpload else { return rows }
            var saved = rows
            saved[index].state = self == .pause ? .paused : .cancelled
            saved[index].message = self == .pause
                ? tr("已暂停。继续时会先核对云端。")
                : tr("已取消本次上传。上次退出时尚在清理，请核对云端结果。")
            return saved
        }
    }
    private var uploadStop: Stop?
    private var preparingForQuit = false
    private struct DownloadKey: Hashable {
        let account: String
        let id: UUID
    }
    private struct DownloadLifetime {
        var cancel: (@MainActor () -> Void)?
        var stop: Stop?
        var waiters: [CheckedContinuation<Void, Never>] = []
    }
    private var downloads: [DownloadKey: DownloadLifetime] = [:]
    private var discardedDownloads: [DownloadKey: Task<Void, Never>] = [:]
    private var meters: [TransferSampleKey: TransferRateMeter] = [:]
    private var rateHistory = TransferRateHistory()
    private var listing: Task<Void, Never>?
    private var mutation: Task<Void, Never>?
    private var quotaTask: Task<Void, Never>?
    private(set) var lastQuota: Date?
    private var listingID = UUID()
    private var subscriptions = Set<AnyCancellable>()
    private var activityPoll: Task<Void, Never>?
    private var lastFinderContact = Date.distantPast
    private var finderReadFailures: Int { activitySchedule.failures }
    @Published private(set) var finderStatusStale = false
    private var lastActivity = Data()
    private var pendingFinderStops: Set<UUID> = []
    private var readInitialFinderSnapshot = false
    private var notificationSelection: String?
    private var activitySchedule = FinderActivityPollSchedule()
    init(cloud: CloudModel, historyFile: URL? = nil) {
        self.cloud = cloud
        self.historyFile = historyFile ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("KCloud+/uploads.json")
        hiddenFinderFile = self.historyFile.deletingLastPathComponent().appendingPathComponent("hidden-finder-transfers.json")
        archivedIssueFile = self.historyFile.deletingLastPathComponent().appendingPathComponent("archived-sync-issues.json")
        recentUploadFile = self.historyFile.deletingLastPathComponent().appendingPathComponent("recent-cloud-uploads.json")
        uploadBatchFile = self.historyFile.deletingLastPathComponent().appendingPathComponent("upload-batches.json")
        uploadCheckFile = self.historyFile.deletingLastPathComponent().appendingPathComponent("upload-evidence.json")
        cloud.workspace = self
        checkHistory = recordStore.load(uploadCheckFile) ?? [:]
        uploadBatchHistory = recordStore.load(uploadBatchFile) ?? [:]
        hiddenFinder = recordStore.load(hiddenFinderFile) ?? [:]
        archivedIssues = recordStore.load(archivedIssueFile) { bytes in
            let legacy = try JSONDecoder().decode([String: Set<String>].self, from: bytes)
            return legacy.mapValues { ClearedSyncIssueLog(previousKeys: $0) }
        } ?? [:]
        managedRecentUploads = recordStore.load(recentUploadFile) ?? [:]
        recordProblem = recordStore.problem
        do {
            let result = TransferLedger.load(self.historyFile)
            ledgerLocked = result.blocked
            recoveryNotice = result.notice
            if result.blocked { persistenceProblem = result.notice }
            managed = result.items.filter { !$0.isFinder }.map {
                var item = $0
                let resumable = item.file != nil && item.directory != nil &&
                    (item.state == .queued || item.uploadBatchID != nil || item.interruptedUpload != nil)
                if item.isUpload && resumable && (item.state == .running || item.state == .queued) {
                    item.state = .queued
                    item.message = tr("等待恢复。会先核对云端再继续上传。")
                } else if item.state == .running || item.state == .queued {
                    item.state = .failed
                    item.message = item.isUpload ? tr("上次运行已结束。请核对云端目标后点击重试。") :
                        tr("上次下载已中断。重试时会检查可用的断点。")
                }
                return item
            }
        }
        synchronizeAccount()
        cloud.objectWillChange.debounce(for: .milliseconds(30), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.synchronizeAccount()
                self?.trackReconnection()
                self?.rebuildIssues()
            }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: .init("MochiMountAuthorizationRepaired"))
            .receive(on: RunLoop.main).sink { [weak self] notice in
                guard let self, let key = notice.object as? String, key == self.account else { return }
                self.refreshFinderActivity()
                self.startNext()
                self.rebuildIssues(silent: true)
            }.store(in: &subscriptions)
        DistributedNotificationCenter.default().publisher(for: .init("app.kcloudplus.desktop.upload-changed"))
            .receive(on: RunLoop.main).sink { [weak self] _ in self?.readFinderActivity(onNotification: true) }
            .store(in: &subscriptions)
        Timer.publish(every: 0.6, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            guard let self else { return }
            if self.jobs.contains(where: { $0.speedBytesPerSecond != nil }) { self.publishJobs(telemetryOnly: true) }
            if self.rateHistory.sample(jobs: self.jobs, at: ProcessInfo.processInfo.systemUptime) {
                self.objectWillChange.send()
            }
            if !self.schedulingNote.isEmpty || self.managed.contains(where: { $0.state == .queued }) {
                self.startNext()
            }
            self.readFinderActivity()
            self.probeFinderQueue()
            self.updateMotion(at: ProcessInfo.processInfo.systemUptime)
            self.retryRecoveredCheck()
            let finderReporting = self.cloud.nativeFinderEnabled && self.finderReadFailures == 0 &&
                (0..<30).contains(Date().timeIntervalSince(self.lastFinderContact))
            self.batchAlerts.update(account: self.account, batches: self.uploadBatches,
                running: Set(self.jobs.lazy.filter { $0.state == .running && (!$0.isFinder || finderReporting) }.map(\.id)),
                ready: self.cloud.readyForManagedUpload)
        }.store(in: &subscriptions)
    }

    private func synchronizeAccount() {
        let new = cloud.savedConnectionID
        guard new != account else { return }
        let prior = account
        account = new
        safetyRefresh?.cancel()
        safetyRefresh = nil
        lastSafetyCheck = nil
        lastSafetyEnabled = nil
        safetyChecked = false; safetyReason = nil; trafficToday = TrafficDay(date: Date()); schedulingNote = ""
        heldDirectoryChildren = nil
        issueAction?.cancel()
        issueAction = nil
        pendingIssueProbe?.cancel()
        pendingIssueProbe = nil
        checkingFinderQueue = false
        reviewCandidates.removeAll()
        reviewedSnapshot.removeAll()
        pastFinderFailures.removeAll()
        finderQueue = FinderQueueHealth()
        cacheUsageTask?.cancel()
        cacheUsageTask = nil
        cacheUsageDate = nil
        rescanAfterCurrent = false
        uploadCopiesRun = UUID()
        uploadCopiesTask?.cancel()
        uploadCopiesTask = nil
        recentUploads = []; uploadCopyStatus = [:]; uploadCopiesBusy = false; releasingUploadCopies = false; uploadCopySummary = ""
        checkSession = UUID()
        previousHealth = .idle
        receiptBackoff = ReceiptBackoff()
        manuallyPaused.removeAll()
        nextRefill = .distantPast
        rechecks = []
        checkingUploadIDs = []; cloudUploadChecks = new.flatMap { checkHistory[$0] } ?? [:]; requestedTransferID = nil
        uploadBatches = []; requestedUploadBatchID = nil
        finderDiskUsage = nil; appDiskUsage = nil; cacheUsageBusy = false; cacheUsageMessage = ""
        selectedIssueID = nil; issueActionMessage = ""
        notificationSelection = nil
        notifications.clear()
        meters.removeAll()
        rateHistory = TransferRateHistory()
        listingID = UUID()
        listing?.cancel(); quotaTask?.cancel(); mutation?.cancel(); runner?.cancel()
        if let prior {
            // Tasks from a removed or replaced profile must never run on another account.
            // The row disappears for the new account, but cancellation and cleanup still belong to the old task.
            for key in downloads.keys.filter({ $0.account == prior }) { requestDownloadStop(key, as: .cancel) }
            cache.reset()
            managed.removeAll { $0.account == prior }
            hiddenFinder.removeValue(forKey: prior)
            saveHiddenFinder()
            archivedIssues.removeValue(forKey: prior)
            save(archivedIssues, to: archivedIssueFile)
            managedRecentUploads.removeValue(forKey: prior)
            save(managedRecentUploads, to: recentUploadFile)
            checkHistory.removeValue(forKey: prior)
            save(checkHistory, to: uploadCheckFile)
            uploadBatchHistory.removeValue(forKey: prior)
            save(uploadBatchHistory, to: uploadBatchFile)
            saveHistory()
        }
        isListing = false; isMutating = false; listingConfirmed = false
        entries = []; finder = []; listingMessage = ""; openCapacitySummary = ""; openCapacityBusy = false
        usedBytes = nil; availableBytes = nil; lastQuota = nil
        activityPoll?.cancel()
        activityPoll = nil
        activitySchedule = FinderActivityPollSchedule()
        lastActivity = Data()
        lastFinderContact = .distantPast
        finderStatusStale = false
        pendingFinderStops.removeAll()
        readInitialFinderSnapshot = false
        if new != nil, let url = URL(string: cloud.savedEndpoint) {
            breadcrumbs = [CloudBreadcrumb(url: url, name: tr("授权目录"))]
        } else { breadcrumbs = [] }
        publishJobs(silentIssues: true)
    }

    func refresh() {
        synchronizeAccount()
        guard !isMutating, let path = breadcrumbs.last?.url, let key = account else { return }
        listing?.cancel()
        let ticket = UUID()
        listingID = ticket
        isListing = true
        listingConfirmed = false
        listingMessage = ""
        listing = Task {
            defer { if listingID == ticket { isListing = false } }
            do {
                let c = try cloud.accessCredentials()
                let list = try await DAVFiles.list(endpoint: c.endpoint, username: c.username, password: c.password, directory: path, requireComplete: true)
                guard !Task.isCancelled, listingID == ticket, cloud.savedConnectionID == key else { return }
                let rules = cloud.nativeFinderEnabled && path.pathComponents == c.endpoint.pathComponents
                    ? try await NativeProviderHost.protectedTrash(account: key, .init(action: .rules)) : nil
                guard !Task.isCancelled, listingID == ticket, cloud.savedConnectionID == key else { return }
                entries = list.filter { $0.name != rules?.reservedDirectory }.map(CloudRemoteEntry.init(remote:))
                listingConfirmed = true
                let hits = entries.compactMap { entry -> IndexHit? in
                    guard let path = try? BrowserSafety.relative(entry.remote.url, endpoint: c.endpoint) else { return nil }
                    return IndexHit(parts: path, directory: entry.isDirectory, size: entry.size, modified: entry.modified)
                }
                Task { await SearchIndex.shared.merge(hits, account: key, listing: Array(path.pathComponents.dropFirst(c.endpoint.pathComponents.count))) }
                if lastQuota.map({ Date().timeIntervalSince($0) > 60 }) ?? true { fetchQuota(c) }
            } catch {
                guard !Task.isCancelled, listingID == ticket else { return }
                listingMessage = (entries.isEmpty ? tr("目录读取失败。") : tr("刷新失败，显示上次读取的内容。")) + error.localizedDescription
            }
        }
    }

    func refreshQuotaIfNeeded() {
        guard lastQuota.map({ Date().timeIntervalSince($0) > 120 }) ?? true,
              cloud.connectionHealth == .healthy, let c = try? cloud.accessCredentials() else { return }
        fetchQuota(c)
    }
    private func fetchQuota(_ c: DAVAccessCredentials) {
        quotaTask?.cancel()
        lastQuota = Date()
        quotaTask = Task {
            let info = try? await DAVFiles.quota(endpoint: c.endpoint, username: c.username, password: c.password)
            guard !Task.isCancelled, cloud.savedConnectionID == c.connectionID else { return }
            usedBytes = info?.used; availableBytes = info?.available
        }
    }

    func check123Capacity(token: String) {
        guard !openCapacityBusy, let key = cloud.savedConnectionID, let endpoint = URL(string: cloud.savedEndpoint) else { return }
        openCapacityBusy = true
        openCapacitySummary = ""
        Task {
            defer { if cloud.savedConnectionID == key { openCapacityBusy = false } }
            do {
                let c = try cloud.accessCredentials()
                let result = try await OpenCapacity.fetch(token: token, webDAVAccount: c.username, endpoint: endpoint)
                guard key == cloud.savedConnectionID else { return }
                func bytes(_ value: Int64?) -> String {
                    value.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? tr("未提供")
                }
                openCapacitySummary = tr("已用  \(bytes(result.used))\n永久空间  \(bytes(result.permanent))\n临时空间  \(bytes(result.temporary))\n查询时间  \(Date().formatted(date: .abbreviated, time: .shortened))")
            } catch {
                if key == cloud.savedConnectionID { openCapacitySummary = error.localizedDescription }
            }
        }
    }

    func enter(_ entry: CloudRemoteEntry) {
        guard !busy, entries.contains(entry), entry.isDirectory else { return }
        breadcrumbs.append(CloudBreadcrumb(url: entry.remote.url, name: entry.name))
        entries = []
        refresh()
    }

    func go(to crumb: CloudBreadcrumb) {
        guard !busy, let index = breadcrumbs.firstIndex(of: crumb) else { return }
        breadcrumbs = Array(breadcrumbs.prefix(index + 1)); entries = []
        refresh()
    }

    func createDirectory(_ name: String) {
        mutate { path, c in
            let url = try DAVFiles.safeChildURL(endpoint: c.endpoint, directory: path, name: name)
            _ = try await self.checkWriteRules(url, credentials: c)
            try await DAVFiles.createFolder(endpoint: c.endpoint, username: c.username, password: c.password, directory: path, name: name)
        }
    }

    func prepareFinderDeletion(_ entry: CloudRemoteEntry) async -> String? {
        guard let key = account, entries.contains(entry), !cloud.savedReadOnly,
              let endpoint = cloud.savedProfile?.endpoint else { return nil }
        guard cloud.nativeFinderEnabled else {
            listingMessage = tr("请先启用访达位置。删除由访达统一处理，以保留文件夹保护规则。")
            return nil
        }
        do {
            let path = try BrowserSafety.relative(entry.remote.url, endpoint: endpoint)
            let rules = try await NativeProviderHost.protectedTrash(account: key, .init(action: .rules))
            guard key == cloud.savedConnectionID, entries.contains(entry), cloud.nativeFinderEnabled else { return nil }
            guard path.first != rules.reservedDirectory else { throw CloudFailure(tr("恢复区由「最近删除」管理。")) }
            return rules.protects(path, directory: entry.isDirectory)
                ? tr("当前目录已保护。通过此 Mac 的访达删除后，恢复副本保留 7 天。")
                : tr("当前目录未受保护。删除后无法从 MochiMount 的「最近删除」恢复。")
        } catch {
            if account == key { listingMessage = tr("无法确认保护规则，已停止操作。\(error.localizedDescription)") }
            return nil
        }
    }

    func revealForDeletion(_ entry: CloudRemoteEntry) {
        guard let key = account, entries.contains(entry), !cloud.savedReadOnly,
              let endpoint = cloud.savedProfile?.endpoint, cloud.nativeFinderEnabled else { return }
        Task {
            do {
                let path = try BrowserSafety.relative(entry.remote.url, endpoint: endpoint)
                let rules = try await NativeProviderHost.protectedTrash(account: key, .init(action: .rules))
                let state = try await NativeProviderHost.state(account: key)
                guard cloud.savedConnectionID == key, state.enabled, let root = state.root,
                      cloud.mountedPath == root.path, entries.contains(entry) else { throw DAVFileError.stale }
                let url = try BrowserSafety.finderSelection(path, in: root, rules: rules)
                NSWorkspace.shared.activateFileViewerSelecting([url])
                listingMessage = tr("已请求访达定位。请核对选中的项目后再移到废纸篓。")
            } catch {
                if account == key { listingMessage = tr("无法定位访达项目。\(error.localizedDescription)") }
            }
        }
    }

    private func mutate(_ operation: @escaping (URL, DAVAccessCredentials) async throws -> Void) {
        guard !busy, !cloud.savedReadOnly, let key = account, let path = breadcrumbs.last?.url else { return }
        isMutating = true
        listingMessage = ""
        mutation = Task {
            do {
                let c = try cloud.accessCredentials()
                try await operation(path, c)
                guard cloud.savedConnectionID == key, !Task.isCancelled else { return }
                isMutating = false; lastQuota = nil; refresh()
            } catch {
                guard cloud.savedConnectionID == key, !Task.isCancelled else { return }
                isMutating = false
                listingMessage = error.localizedDescription
            }
        }
    }

    private func checkWriteRules(_ target: URL, credentials c: DAVAccessCredentials) async throws -> Bool {
        let path = try BrowserSafety.relative(target, endpoint: c.endpoint)
        guard !BrowserSafety.possibleVault(path) else { throw CloudFailure(tr("请勿将文件写入云端恢复区。")) }
        if cloud.nativeFinderEnabled {
            let rules = try await NativeProviderHost.protectedTrash(account: c.connectionID, .init(action: .rules))
            if let hold = rules.globalWriteHold { throw CloudFailure(tr("已暂停写入，请在最近删除中复核。") + hold.reason) }
        }
        let verify = cloud.nativeFinderEnabled
            ? try await NativeProviderHost.enhancedVerification(account: c.connectionID, endpoint: c.endpoint, remote: target)
            : true
        guard c.connectionID == cloud.savedConnectionID, !cloud.savedReadOnly else { throw DAVFileError.stale }
        return verify
    }

    func freezeUploads(_ urls: [URL], at date: Date) {
        guard !preparingSnapshot, let key = account, let directory = breadcrumbs.last?.url, !cloud.savedReadOnly else { return }
        let batch = UUID()
        preparingSnapshot = true
        Task {
            defer { preparingSnapshot = false }
            var rows = [CloudTransferItem]()
            do {
                for file in urls {
                    let id = UUID()
                    let copy = try await QueueSnapshot.freeze(file, id: id)
                    rows.append(CloudTransferItem(id: id, name: file.lastPathComponent, totalBytes: copy.1,
                        notBefore: date, frozen: true, direction: "upload", file: copy.0,
                        directory: directory, uploadBatchID: batch, account: key))
                }
                guard !cloud.savedReadOnly, !preparingForQuit, account == key else { throw DAVFileError.stale }
                managed.insert(contentsOf: rows.reversed(), at: 0)
                saveHistory(); publishJobs(); startNext()
            } catch {
                rows.forEach { QueueSnapshot.release($0.id) }
                recoveryNotice = tr("没有加入定时队列。无法锁定原件，请检查内容是否变化和可用空间。") + error.localizedDescription
            }
        }
    }
    func upload(_ urls: [URL], notBefore: Date? = nil) {
        synchronizeAccount()
        guard !cloud.savedReadOnly, let key = account, let dir = breadcrumbs.last?.url else { return }
        let batch = UUID()
        let new = urls.filter(\.isFileURL).map { file in
            CloudTransferItem(name: file.lastPathComponent, totalBytes: (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init), notBefore: notBefore, direction: "upload",
                              bookmark: try? file.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                                               includingResourceValuesForKeys: nil, relativeTo: nil),
                              file: file, directory: dir, uploadBatchID: batch, account: key)
        }
        managed.insert(contentsOf: new.reversed(), at: 0)
        saveHistory(); publishJobs(); startNext()
    }

    func retry(_ id: UUID) { retry(id, as: nil) }
    func retry(_ id: UUID, as name: String) { retry(id, as: Optional(name)) }
    private func retry(_ id: UUID, as name: String?) {
        guard let index = managedIndex(id), managed[index].canRetry else { return }
        if !managed[index].isUpload { guard name == nil else { return }; restartDownload(managed[index]); return }
        guard !cloud.savedReadOnly else { return }
        if let name { managed[index].name = name }
        queueUpload(index)
    }

    func pause(_ id: UUID) { stop(id, as: .pause) }
    func cancel(_ id: UUID) {
        if let row = finder.first(where: { $0.id == id }), row.canCancel {
            cancelFinderDownload(row)
        } else { stop(id, as: .cancel) }
    }

    private func cancelFinderDownload(_ row: CloudTransferItem) {
        guard row.account == account, !row.isUpload, pendingFinderStops.insert(row.id).inserted else { return }
        publishJobs()
        Task {
            do { try await NativeProviderHost.cancelDownload(account: row.account, id: row.id) }
            catch {
                if row.account == account, let index = finder.firstIndex(where: { $0.id == row.id }) {
                    pendingFinderStops.remove(row.id)
                    finder[index].message = error.localizedDescription
                    publishJobs()
                }
            }
            if row.account == account { refreshFinderActivity() }
        }
    }

    private func stop(_ id: UUID, as intent: Stop) {
        guard let index = managedIndex(id), let row = jobs.first(where: { $0.id == id }),
              intent == .pause ? row.canPause : row.canCancel else { return }
        switch managed[index].state {
        case .running where !row.isUpload:
            managed[index].message = intent == .pause ? tr("正在暂停下载…") : tr("正在取消下载…")
            requestDownloadStop(DownloadKey(account: row.account, id: id), as: intent)
        case .running:
            guard runningID == id, uploadStop == nil else { return }
            uploadStop = intent
            managed[index].message = intent == .pause ? tr("正在暂停并清理上传暂存…") : tr("正在取消并清理上传暂存…")
            runner?.cancel()
        case .queued, .paused:
            if intent == .cancel && !row.isUpload { discardPartial(for: managed[index]) }
            managed[index].state = intent == .pause ? .paused : .cancelled
            managed[index].message = intent == .pause ? tr("已暂停等待中的任务。") : tr("已取消任务。")
        default: return
        }
        saveHistory(); publishJobs()
    }

    func resume(_ id: UUID) {
        guard let index = managedIndex(id), managed[index].canResume else { return }
        if managed[index].isUpload {
            guard !cloud.savedReadOnly else { return }
            queueUpload(index)
        } else {
            restartDownload(managed[index])
        }
    }

    private func managedIndex(_ id: UUID) -> Int? { managed.firstIndex { $0.id == id && $0.account == account } }

    private func queueUpload(_ index: Int) {
        managed[index].bytesDone = 0
        managed[index].recoveryCount = nil
        managed[index].retryAfter = nil
        managed[index].state = .queued
        managed[index].message = ""
        managed[index].uploadConfirmation = nil
        managed[index].finalUploadURL = nil
        if cloudUploadChecks.removeValue(forKey: managed[index].id) != nil { saveUploadChecks() }
        saveHistory(); publishJobs(); startNext()
    }

    private func restartDownload(_ item: CloudTransferItem) {
        guard let entry = item.downloadEntry else { return }
        let key = DownloadKey(account: item.account, id: item.id)
        if let cleanup = discardedDownloads[key] {
            Task {
                await cleanup.value
                guard let index = managedIndex(item.id), managed[index].canRetry || managed[index].canResume else { return }
                restartDownload(managed[index])
            }
            return
        }
        if !cache.perform(item.pinAfterDownload == true ? .pin : .open, entry: entry, model: cloud,
                          workspace: self, resuming: item.id) {
            update(item.id) { $0.message = tr("应用离线库正在处理另一项操作。请完成该操作后再继续。") }
            saveHistory()
        }
    }

    func removeRecord(_ id: UUID) {
        guard let item = jobs.first(where: { $0.id == id }), item.canRemoveRecord, item.account == account else { return }
        if item.isFinder {
            hiddenFinder[item.account, default: []].insert(id)
            saveHiddenFinder()
        } else {
            rememberAppUploads([item])
            discardPartial(for: item)
            let original = managed
            managed.removeAll { $0.id == id && $0.account == item.account }
            saveHistory()
            if !persistenceProblem.isEmpty { managed = original; publishJobs(); return }
            if item.frozen == true { QueueSnapshot.release(id) }
        }
        // A hidden transfer can still have a recent-upload copy. Keep its latest proof.
        publishJobs()
    }

    func clearCompletedTransfers() {
        guard let account else { return }
        let completed = jobs.filter { $0.state == .succeeded || $0.state == .cancelled }
        let local = Set(completed.filter { !$0.isFinder }.map(\.id))
        let native = completed.filter(\.isFinder).map(\.id)
        if !local.isEmpty {
            let original = managed
            rememberAppUploads(completed.filter { !$0.isFinder })
            managed.removeAll { $0.account == account && local.contains($0.id) }
            saveHistory()
            if !persistenceProblem.isEmpty { managed = original; publishJobs(); return }
            completed.filter { !$0.isFinder && $0.frozen == true }.forEach { QueueSnapshot.release($0.id) }
        }
        if !native.isEmpty {
            hiddenFinder[account, default: []].formUnion(native)
            saveHiddenFinder()
        }
        publishJobs()
    }

    private func ranked(_ jobs: [CloudTransferItem]) -> [CloudTransferItem] {
        let small = UserDefaults.standard.bool(forKey: "mm.queue.small")
        return jobs.sorted {
            if $0.priority != $1.priority { return ($0.priority ?? .max) < ($1.priority ?? .max) }
            if small && $0.totalBytes != $1.totalBytes { return ($0.totalBytes ?? .max) < ($1.totalBytes ?? .max) }
            return $0.date < $1.date
        }
    }
    func prioritize(_ id: UUID, before target: UUID? = nil) {
        var ids = ranked(managed.filter { $0.state == .queued && $0.account == account && $0.isUpload }).map(\.id)
        guard let i = ids.firstIndex(of: id), target != id else { return }
        ids.remove(at: i)
        if let target, !ids.contains(target) { return }
        ids.insert(id, at: target.flatMap { ids.firstIndex(of: $0) } ?? 0)
        let rank = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1,$0) })
        for i in managed.indices where managed[i].account == account { managed[i].priority = rank[managed[i].id] }
        saveHistory(); publishJobs(); startNext()
    }
    private func startNext() {
        let now = Date()
        guard persistenceProblem.isEmpty, !preparingForQuit, runner == nil, !cloud.isBusy, cloud.readyForManagedUpload, !cloud.savedReadOnly else { return }
        let waiting = ranked(managed.filter {
            $0.account == account && $0.isUpload && $0.state == .queued && $0.file != nil && $0.directory != nil
                && ($0.retryAfter ?? .distantPast) <= now && ($0.notBefore ?? .distantPast) <= now
        })
        let prefs = UserDefaults.standard
        let cap = prefs.integer(forKey: "mm.queue.cap")
        let night = prefs.bool(forKey: "mm.queue.night")
        var note = ""
        let next = waiting.first { job in
            if let reason = QueuePlanning.ready(bytes: job.totalBytes, used: trafficToday.total, cap: cap, night: night, now: now) {
                note = reason
                return false
            }
            return true
        }
        if schedulingNote != note { schedulingNote = note }
        guard let job = next, let file = job.file, let dir = job.directory else { return }
        runningID = job.id
        uploadStop = nil
        let attempt = UUID()
        update(job.id) {
            $0.state = .running
            $0.notBefore = nil
            $0.attempt = attempt
            if $0.issueKind == "authorization" { $0.issueKind = nil }
            if job.interruptedUpload != nil { $0.message = tr("正在核对云端文件…") }
        }
        runner = Task { [self] in
            defer {
                runningID = nil; runner = nil; uploadStop = nil
                saveHistory(); publishJobs(); startNext()
            }
            do {
                try Task.checkCancellation()
                guard !cloud.savedReadOnly else { throw CloudFailure(tr("已启用只读模式。")) }
                let c = try cloud.accessCredentials()
                guard c.connectionID == job.account else { throw CloudFailure(tr("原连接已更改。")) }
                let target = try DAVFiles.safeChildURL(endpoint: c.endpoint, directory: dir, name: job.name)
                let verify = try await checkWriteRules(target, credentials: c)
                let upload = try await uploadOrRecover(job, file: file, directory: dir, credentials: c, attempt: attempt)
                let final = upload.entry
                var confirmation = UploadConfirmation(final)
                confirmation?.fingerprint = upload.proof
                if verify {
                    update(job.id) { $0.message = tr("已提交 · 正在回读云端内容…") }
                    // Keep the upload journal intact until the cloud bytes are proven.
                    // A retry checks the existing destination before considering another PUT.
                    guard try await ManagedUpload.matches(final, proof: upload.proof, credentials: c) else {
                        throw CloudFailure(tr("文件已经提交，但云端内容不一致。请保留原件并重新核对。"))
                    }
                    confirmation?.contentVerifiedAt = Date()
                }
                try AppUploadBaselines().save(upload.proof, remote: final.url, account: c.connectionID,
                                              at: confirmation?.confirmedAt ?? Date())
                update(job.id) { item in
                    item.state = .succeeded
                    item.totalBytes = final.size
                    if let size = final.size { item.bytesDone = size }
                    item.uploadConfirmation = confirmation
                    item.finalUploadURL = final.url
                    item.message = ""
                    item.retryAfter = nil
                }
                if let completed = managed.first(where: { $0.id == job.id }) {
                    rememberAppUploads([completed])
                    if completed.frozen == true {
                        saveHistory()
                        if persistenceProblem.isEmpty { QueueSnapshot.release(completed.id) }
                    }
                }
                if UserDefaults.standard.integer(forKey: "mm.queue.cap") > 0 { await checkSafety() }
                if dir == breadcrumbs.last?.url && !isMutating && cloud.savedConnectionID == c.connectionID { lastQuota = nil; refresh() }
            } catch {
                let stop = Stop.resolution(for: error, requested: uploadStop)
                let blocked = ReconnectReason.recognizes(ManagedUpload.cause(error))
                if blocked { cloud.requireReauthorization(account: job.account) }
                update(job.id) { item in
                    if let stop {
                        switch stop {
                        case .keepForRestart:
                            item.state = .queued; item.message = tr("已保留任务，下次启动后继续。")
                        case .pause:
                            item.state = .paused; item.message = tr("已暂停。继续时会先核对云端。")
                        case .cancel:
                            item.state = .cancelled; item.message = tr("上传已取消。")
                        }
                        if case ManagedUploadError.cleanup = error {
                            item.message += " " + error.localizedDescription
                        } else if !(ManagedUpload.cause(error) is CancellationError) {
                            item.message += " " + error.localizedDescription + tr(" 请核对云端结果。")
                        }
                    } else if case ManagedUploadError.sourceRemoved = ManagedUpload.cause(error) {
                        item.state = .cancelled; item.message = error.localizedDescription
                        item.sourceWithdrawn = true
                    } else if blocked {
                        item.state = .queued
                        item.issueKind = "authorization"
                        item.message = tr("等待重新验证应用密码。")
                    } else if ManagedUpload.canRecover(error), (item.recoveryCount ?? 0) < 4 {
                        let delays: [TimeInterval] = [4, 15, 45, 120]
                        let retries = max(0, item.recoveryCount ?? 0)
                        item.state = .queued
                        item.retryAfter = Date().addingTimeInterval(delays[retries])
                        item.recoveryCount = retries + 1
                        item.message = tr("等待恢复 · \(error.localizedDescription)")
                    } else {
                        item.state = .failed; item.message = error.localizedDescription
                    }
                }
            }
        }
        saveHistory(); publishJobs()
    }

    private func uploadOrRecover(_ job: CloudTransferItem, file: URL, directory: URL,
                                 credentials: DAVAccessCredentials, attempt: UUID) async throws -> (entry: DAVEntry, proof: UploadFingerprint) {
        if let journal = job.interruptedUpload {
            let target = try DAVFiles.safeChildURL(endpoint: credentials.endpoint, directory: directory, name: job.name)
            if journal.target == target {
                if let committed = try await ManagedUpload.recover(journal, at: target, credentials: credentials),
                   let proof = journal.fingerprint { return (committed, proof) }
            } else {
                try await ManagedUpload.discardStaging(journal, credentials: credentials)
            }
        }
        try Task.checkCancellation()
        var stale = false
        let source: URL
        if let bookmark = job.bookmark {
            do {
                source = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
                                 relativeTo: nil, bookmarkDataIsStale: &stale)
            } catch {
                if ManagedUpload.missingLocalFile(error) { throw ManagedUploadError.sourceRemoved }
                throw error
            }
        } else { source = file }
        let accessing = source.startAccessingSecurityScopedResource()
        defer { if accessing { source.stopAccessingSecurityScopedResource() } }
        if stale, let bookmark = try? source.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                                         includingResourceValuesForKeys: nil, relativeTo: nil) {
            update(job.id) { $0.bookmark = bookmark }
        }
        update(job.id) { $0.bytesDone = 0; $0.message = "" }
        return try await sendUpload(job: job, file: source, directory: directory, credentials: credentials, attempt: attempt)
    }

    private func sendUpload(job: CloudTransferItem, file: URL, directory: URL, credentials: DAVAccessCredentials, attempt: UUID) async throws -> (entry: DAVEntry, proof: UploadFingerprint) {
        let (samples, producer) = AsyncStream<(Int64, Int64)>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observer = Task {
            for await (done, total) in samples {
                update(job.id) { item in
                    guard item.state == .running, item.attempt == attempt else { return }
                    item.bytesDone = max(item.bytesDone, done)
                    item.totalBytes = total >= 0 ? total : nil
                }
            }
        }
        let final: (entry: DAVEntry, proof: UploadFingerprint)
        do {
            final = try await ManagedUpload.sendRecorded(file: file, name: job.name, directory: directory, credentials: credentials,
                attempt: attempt, checkpoint: { journal in
                    try await self.persistUploadCheckpoint(journal, job: job.id, account: job.account)
                }) { done, total in producer.yield((done, total)) }
        } catch {
            producer.finish()
            await observer.value
            throw error
        }
        producer.finish()
        // Publish the final byte acknowledgement before the row becomes terminal.
        await observer.value
        return final
    }

    private func persistUploadCheckpoint(_ journal: InterruptedUpload, job: UUID, account: String) throws {
        guard self.account == account, let index = managedIndex(job), managed[index].attempt == journal.attempt else {
            throw CancellationError()
        }
        managed[index].interruptedUpload = journal
        try persistLedger()
    }

    private func update(_ id: UUID, _ action: (inout CloudTransferItem) -> Void) {
        guard let index = managed.firstIndex(where: { $0.id == id }) else { return }
        action(&managed[index]); publishJobs()
    }

    func recordDownload(id: UUID, account key: String, name: String, state: CloudTransferState, bytesDone: Int64,
                        totalBytes: Int64?, message: String = "", entry: DAVEntry? = nil, pin: Bool? = nil) {
        synchronizeAccount()
        let transfer = DownloadKey(account: key, id: id)
        let paused = state == .cancelled && downloads[transfer]?.stop == .pause
        if state.isTerminal { releaseDownload(transfer) }
        guard key == account, !name.isEmpty, state == .running || state.isTerminal else { return }
        let existing = managed.firstIndex { $0.id == id && $0.account == key && !$0.isUpload }
        if let existing, managed[existing].state != .running { return }
        let index: Int
        if let existing { index = existing }
        else {
            managed.insert(CloudTransferItem(id: id, name: name, state: .running, direction: "download", account: key), at: 0)
            index = 0
        }
        // A server can ignore Range and send the whole file. Its new 200 response resets progress.
        managed[index].bytesDone = state == .running && bytesDone == 0 ? 0 : max(managed[index].bytesDone, bytesDone)
        if let totalBytes, totalBytes >= 0 { managed[index].totalBytes = totalBytes }
        if let entry { managed[index].downloadEntry = entry }
        if let pin { managed[index].pinAfterDownload = pin }
        managed[index].state = paused ? .paused : state
        if paused { managed[index].message = tr("已暂停。继续时会核对云端版本，有可用断点时接着下载。") }
        else if !message.isEmpty { managed[index].message = message }
        if state == .running, downloads[transfer] == nil { downloads[transfer] = DownloadLifetime() }
        if existing == nil || state != .running { saveHistory() }
        publishJobs()
    }

    func beginDownloadResume(id: UUID, account key: String) -> Bool {
        guard key == account, cloud.savedConnectionID == key, let index = managedIndex(id),
              !managed[index].isUpload, managed[index].canResume || managed[index].canRetry else { return false }
        managed[index].state = .running
        managed[index].attempt = UUID()
        managed[index].bytesDone = 0
        managed[index].message = ""
        downloads[DownloadKey(account: key, id: id)] = DownloadLifetime()
        saveHistory(); publishJobs()
        return true
    }

    func finishCancelledDownloadIfActive(id: UUID, account: String, name: String) {
        let key = DownloadKey(account: account, id: id)
        guard downloads[key] != nil else { return }
        let previous = managed.first { $0.id == id && $0.account == account && !$0.isUpload }
        recordDownload(id: id, account: account, name: name, state: .cancelled,
                       bytesDone: previous?.bytesDone ?? 0, totalBytes: previous?.totalBytes, message: tr("已取消下载"))
    }

    func registerDownloadCancellation(id: UUID, cancel: @escaping @MainActor () -> Void) {
        guard let account else { return }
        let key = DownloadKey(account: account, id: id)
        guard let lifetime = downloads[key], lifetime.stop == nil else { return }
        downloads[key]?.cancel = cancel
        publishJobs()
    }

    private func requestDownloadStop(_ key: DownloadKey, as intent: Stop) {
        let action = downloads[key]?.cancel
        downloads[key]?.cancel = nil
        if downloads[key]?.stop == nil { downloads[key]?.stop = intent }
        action?()
    }

    func isPausingDownload(id: UUID, account: String) -> Bool {
        downloads[DownloadKey(account: account, id: id)]?.stop == .pause
    }

    private func discardPartial(for item: CloudTransferItem) {
        guard let entry = item.downloadEntry, let profile = cloud.savedProfile, item.account == profile.credentialID else { return }
        let key = DownloadKey(account: item.account, id: item.id)
        guard discardedDownloads[key] == nil else { return }
        discardedDownloads[key] = Task {
            try? await LocalFileCache.shared.discardPartial(item.id, url: entry.url, account: item.account,
                                                           endpoint: profile.endpoint, username: profile.username)
            discardedDownloads[key] = nil
        }
    }

    private func releaseDownload(_ key: DownloadKey) {
        downloads.removeValue(forKey: key)?.waiters.forEach { $0.resume() }
    }

    private func saveHistory() {
        let cleared = archivedIssues.mapValues(\.keys)
        managed = Self.retainedTransfers(managed, cleared: cleared)
        do { try persistLedger() } catch { listingMessage = persistenceProblem }
    }
    private func persistLedger() throws {
        guard !ledgerLocked else { throw CloudFailure(persistenceProblem) }
        let snapshot = uploadStop?.checkpoint(managed, runningID: runningID) ?? managed
        do { try TransferLedger.write(snapshot, to: historyFile); persistenceProblem = "" }
        catch {
            persistenceProblem = tr("未能保存传输队列，已暂停启动后续任务。请检查磁盘空间和写入权限。")
            throw error
        }
    }
    func attemptSave() { saveHistory(); publishJobs() }
    func acknowledgeQueueRepair() { recoveryNotice = "" }
    func cancelQuit() {
        preparingForQuit = false
        uploadStop = nil
        publishJobs()
    }

    static func retainedTransfers(_ items: [CloudTransferItem], cleared: [String: Set<String>]) -> [CloudTransferItem] {
        var retained = 0
        return items.filter { item in
            if !item.state.isTerminal { return true }
            if item.frozen == true && item.state != .succeeded { return true }
            if item.state == .failed && cleared[item.account]?.contains(item.issueEventKey) != true { return true }
            retained += 1
            return retained <= 100
        }
    }

    private func saveHiddenFinder() { save(hiddenFinder, to: hiddenFinderFile) }

    private func save<Value: Encodable>(_ value: Value, to file: URL) {
        recordStore.save(value, to: file)
        refreshRecordProblem()
    }

    private func refreshRecordProblem() {
        let problem = recordStore.problem
        if recordProblem != problem { recordProblem = problem }
    }

    func retryRecordSave() {
        // One pass over only the unsuccessful writes, using the current
        // account maps. Never restore a snapshot from a removed account.
        let pending = recordStore.unsaved
        if pending.contains(uploadCheckFile) { recordStore.save(checkHistory, to: uploadCheckFile, mode: .retry) }
        if pending.contains(uploadBatchFile) { recordStore.save(uploadBatchHistory, to: uploadBatchFile, mode: .retry) }
        if pending.contains(hiddenFinderFile) { recordStore.save(hiddenFinder, to: hiddenFinderFile, mode: .retry) }
        if pending.contains(archivedIssueFile) { recordStore.save(archivedIssues, to: archivedIssueFile, mode: .retry) }
        if pending.contains(recentUploadFile) { recordStore.save(managedRecentUploads, to: recentUploadFile, mode: .retry) }
        refreshRecordProblem()
    }

    private func publishJobs(silentIssues: Bool = false, finderSnapshot: Bool = false, telemetryOnly: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        let archived = account.flatMap { archivedIssues[$0]?.keys } ?? []
        let rows = managed.filter { $0.account == account } + finder.filter {
            if hiddenFinder[$0.account]?.contains($0.id) == true && $0.state.isTerminal { return false }
            return $0.account != account || $0.refusedFolder == nil || !archived.contains($0.issueEventKey)
        }
        var active: [TransferSampleKey: TransferRateMeter] = [:]
        let next = rows.map { row -> CloudTransferItem in
            guard row.state == .running else { return row }
            var item = row
            let key = TransferSampleKey(item)
            var meter = meters[key] ?? TransferRateMeter(bytes: item.bytesDone, at: now)
            meter.observe(bytes: item.bytesDone, at: now)
            if cloud.connectionHealth == .offline || (item.isFinder && finderStatusStale) {
                item.speedBytesPerSecond = nil
                item.estimatedSecondsRemaining = nil
            } else {
                (item.speedBytesPerSecond, item.estimatedSecondsRemaining) = meter.estimates(total: item.totalBytes, at: now)
                active[key] = meter
            }
            if item.isFinder {
                if pendingFinderStops.contains(item.id) {
                    item.canStop = false
                    item.message = tr("正在请求访达停止本次下载…")
                }
            } else {
                item.canStop = item.isUpload
                    ? runningID == item.id && uploadStop == nil
                    : downloads[DownloadKey(account: item.account, id: item.id)]?.cancel != nil
            }
            return item
        }.sorted { $0.date > $1.date }
        meters = active
        let order = next.filter { $0.state == .running }
            + ranked(next.filter { $0.state == .queued })
            + next.filter { $0.state != .running && $0.state != .queued }
        if jobs != order { jobs = order }
        // A speed decay tick has no new evidence about failures, receipts or batches.
        guard !telemetryOnly else { return }
        updateRecentUploads()
        rebuildIssues(silent: silentIssues)
        observeUploadBatches(finderSnapshot: finderSnapshot)
    }

    func refreshFinderActivity(ifStale: Bool = false) {
        if ifStale {
            let age = Date().timeIntervalSince(lastFinderContact)
            if activityPoll != nil || (age >= 0 && age < 3) { return }
        }
        activitySchedule.requestRefresh(explicit: !ifStale)
        readFinderActivity()
    }

    private func readFinderActivity(onNotification: Bool = false) {
        guard let key = account, cloud.isMounted, cloud.nativeFinderEnabled else {
            if finderStatusStale { finderStatusStale = false }
            return
        }
        guard activitySchedule.begin(at: Date(), notified: onNotification, inFlight: activityPoll != nil,
                                     uploading: finder.contains { $0.state == .running }) else { return }
        let session = checkSession
        activityPoll = Task {
            // A cancelled poll from a replaced account can outlive the next
            // account's first read. Never clear its task slot or backoff.
            defer { if checkSession == session { activityPoll = nil } }
            do {
                try Task.checkCancellation()
                guard let bytes = try await NativeProviderHost.activity(account: key) else {
                    throw CloudFailure(tr("访达未返回传输记录。"))
                }
                guard !Task.isCancelled, key == account, cloud.nativeFinderEnabled else { return }
                let unchanged = bytes == lastActivity && readInitialFinderSnapshot
                // Never substitute an empty array for an unreadable provider. A
                // false empty report could finalize a batch or prune hidden rows.
                let rows: [FinderActivity]? = unchanged ? nil : try await Task.detached(priority: .utility) {
                    try FinderActivity.snapshot(bytes)
                }.value
                guard !Task.isCancelled, key == account, cloud.nativeFinderEnabled else { return }
                lastFinderContact = Date()
                activitySchedule.succeeded()
                if finderStatusStale { finderStatusStale = false }
                if let rows {
                    lastActivity = bytes
                    updateFinder(rows, account: key)
                } else if uploadBatches.contains(where: { $0.items.contains { $0.missingSince != nil && $0.result.inProgress } }) {
                    observeUploadBatches(finderSnapshot: true)
                }
            } catch {
                guard !Task.isCancelled, key == account, cloud.nativeFinderEnabled else { return }
                activitySchedule.failed()
                if finderReadFailures >= 2 && !finderStatusStale {
                    finderStatusStale = true
                    publishJobs(telemetryOnly: true)
                }
            }
        }
    }

    private func updateFinder(_ activity: [FinderActivity], account key: String) {
        pendingFinderStops.formIntersection(activity.filter { $0.state == .running }.map(\.id))
        let present = Set(activity.map(\.id))
        if let hidden = hiddenFinder[key], !hidden.isSubset(of: present) {
            hiddenFinder[key] = hidden.intersection(present)
            saveHiddenFinder()
        }
        finder = activity.map { $0.transfer(account: key) }
        let repaired = UserDefaults.standard.object(forKey: "MochiMount.authRepair." + key) as? Date ?? .distantPast
        // Legacy folder attempts have no sourceUploadID. Match only an
        // earlier failed create to a later confirmed folder at that exact path.
        var created: [String: UUID] = [:]
        for i in finder.indices.sorted(by: { finder[$0].date > finder[$1].date }) {
            let row = finder[i]
            guard row.isFolderTransfer, let parent = row.parentID, !row.needsFileReview else { continue }
            let key = parent + "/" + row.name
            if row.state == .succeeded, row.itemID != nil { created[key] = row.id }
            else if row.state == .failed, row.itemID == nil, row.sourceUploadID == nil, row.resolvedBy == nil,
                    let success = created[key] { finder[i].resolvedBy = success }
        }
        if finder.contains(where: { $0.authorizationBlocked && $0.state == .failed &&
            $0.resolvedBy == nil && ($0.activityDate ?? $0.date) > repaired }) {
            cloud.requireReauthorization(account: key)
        }
        let initial = !readInitialFinderSnapshot
        readInitialFinderSnapshot = true
        publishJobs(silentIssues: initial, finderSnapshot: true)
        if initial { scheduleRecoveredChecks() }
    }
}

extension WorkspaceModel {
    private var issueRows: [CloudTransferItem] {
        (managed.filter { $0.account == account } + finder).sorted { $0.date > $1.date }
    }

    private func issueGroup(_ row: CloudTransferItem) -> String {
        let direction = row.operation ?? (row.isUpload ? "upload" : "download")
        if row.isFinder {
            if let source = row.sourceUploadID, !source.isEmpty, let parent = row.parentID {
                return "finder:" + direction + ":" + parent + "/" + row.name + ":" + source
            }
            // A failed creation has no persistent item ID yet. A directory retry
            // gains one after MKCOL, so prefer the request key on both sides.
            if row.isFolderTransfer, let parent = row.parentID {
                return "finder:createFolder:\(parent)/\(row.name)"
            }
            return "finder:\(direction):\(row.itemID ?? row.parentID.map { $0 + "/" + row.name } ?? row.id.uuidString)"
        }
        return "app:\(direction):" + row.id.uuidString
    }

    private func issueOperation(_ row: CloudTransferItem) -> String {
        switch row.issueKind {
        case "conflictCopy": return tr("同步冲突")
        case "warning": return tr("备份待检查")
        default: break
        }
        return row.operationTitle
    }

    /// Never turn an old error into a success. We only move non-retryable
    /// metadata notes out of the alert count after a positive system check.
    /// Keep the result tied to this profile, operation and exact event time.
    // Poll the system independently of the visible issue list. A cleared row
    // or a completely empty transfer history must never disable these checks.
    private func reviewPastIssues(_ candidates: Set<FinderHistoryCandidate>) {
        pastFinderFailures.formIntersection(candidates)
        reviewCandidates = candidates
        probeFinderQueue()
    }

    func recheckFinderQueue() {
        refreshFinderActivity()
        if cloud.isConfigured && cloud.connectionHealth != .healthy && cloud.connectionHealth != .checking &&
            cloud.authorizationFailureDate == nil {
            cloud.retryNow()
        }
        probeFinderQueue(explicit: true)
        Task { await checkSafety() }
    }

    private func probeFinderQueue(explicit: Bool = false) {
        guard let key = account, pendingIssueProbe == nil, !preparingForQuit,
              cloud.nativeFinderEnabled, cloud.connectionHealth == .healthy,
              cloud.authorizationFailureDate == nil else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        let ready = readInitialFinderSnapshot && !finderStatusStale && unsettled.isEmpty
        guard explicit || finderQueue.due(at: uptime, historyReady: ready,
                                         hasNewCandidates: !reviewCandidates.isSubset(of: reviewedSnapshot)) else { return }
        let session = checkSession
        // An active transfer does not block reading the queue, but precludes
        // moving old records to history. Revalidate the same IDs on later reads.
        let snapshot = reviewCandidates
        let candidates = ready
            ? Set(snapshot.sorted { $0.updated > $1.updated }.prefix(600)) : []
        let ids = Set(candidates.map(\.id))
        checkingFinderQueue = true
        pendingIssueProbe = Task { [weak self] in
            let response = try? await NativeProviderHost.reviewPriorChanges(account: key, ids: ids)
            guard let self, !Task.isCancelled, self.checkSession == session, self.account == key else { return }
            defer {
                self.checkingFinderQueue = false
                self.pendingIssueProbe = nil
            }
            guard self.cloud.nativeFinderEnabled, self.cloud.connectionHealth == .healthy else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let prior = self.finderQueue
            var queue = prior
            if let response {
                queue.accept(response, at: now, active: !self.unsettled.isEmpty)
            } else {
                queue.fail(at: now)
            }
            self.finderQueue = queue
            if queue.warning && queue.state != prior.state {
                self.cloud.recordQueueEvent(queue.title, detail: queue.detail, recovered: false)
            } else if queue.recoveredAt != prior.recoveredAt {
                self.cloud.recordQueueEvent(tr("访达队列复查通过"), detail: queue.detail, recovered: true)
            }
            if self.failureNotificationsEnabled {
                self.notifications.updateQueue(queue, account: key)
            }
            guard let response, !self.finderStatusStale, self.unsettled.isEmpty,
                  !candidates.isEmpty else { return }
            // Re-check only when the original input changes. More than 600
            // rows must not trigger an immediate loop on the unsubmitted tail.
            self.reviewedSnapshot = snapshot
            let current = self.reviewCandidates.intersection(candidates)
            self.pastFinderFailures.subtract(current)
            self.pastFinderFailures.formUnion(current.filter { response.inactive.contains($0.id) })
            self.rebuildIssues(silent: true)
        }
    }

    // Automatic exit is opt-in; a missing or stale snapshot must veto it.
    func confirmFinderIdle() async -> Bool {
        guard cloud.nativeFinderEnabled else { return !cloud.finderNeedsRepair }
        guard let key = account, finderReadyToExit else { return false }
        let session = checkSession
        await checkSafety()
        guard !Task.isCancelled, checkSession == session, safetyChecked, safetyReason == nil else { return false }
        if let running = pendingIssueProbe { await running.value }
        guard !Task.isCancelled, checkSession == session, account == key else { return false }
        let started = ProcessInfo.processInfo.systemUptime
        probeFinderQueue(explicit: true)
        guard let check = pendingIssueProbe else { return false }
        await check.value
        return !Task.isCancelled && account == key && checkSession == session && cloud.nativeFinderEnabled &&
            finderReadyToExit && safetyChecked && safetyReason == nil && (finderQueue.checkedUptime ?? -1) >= started &&
            finderQueue.recentAndEmpty(at: ProcessInfo.processInfo.systemUptime)
    }

    var finderQueueEnabled: Bool { cloud.nativeFinderEnabled }
    var queueUnavailable: String? {
        if cloud.authorizationFailureDate != nil { return tr("需要重新验证云盘授权") }
        if cloud.finderNeedsRepair { return tr("访达位置需要检查") }
        if !cloud.nativeFinderEnabled { return tr("访达位置未启用") }
        if cloud.connectionHealth != .healthy { return cloud.connectionHealth.title }
        if finderStatusStale { return tr("访达传输状态待更新") }
        return nil
    }

    var queueNeedsAttention: Bool {
        !recordProblem.isEmpty || !persistenceProblem.isEmpty || cloud.finderNeedsRepair ||
        (cloud.nativeFinderEnabled && (finderQueue.warning || finderStatusStale ||
                                     (lastSafetyEnabled == true && !safetyChecked)))
    }

    var queueSummary: String {
        if !persistenceProblem.isEmpty { return tr("传输队列未保存") }
        if !recordProblem.isEmpty { return tr("本机记录需要检查") }
        if let queueUnavailable { return queueUnavailable }
        if lastSafetyEnabled == true && !safetyChecked { return tr("暂时无法核实写入保护") }
        return finderQueue.title
    }

    var queueDetail: String {
        if !persistenceProblem.isEmpty { return persistenceProblem }
        if !recordProblem.isEmpty { return recordProblem }
        if queueUnavailable != nil { return tr("当前无法确认队列已清空，连接就绪后会自动检查。") }
        if lastSafetyEnabled == true && !safetyChecked { return tr("正在自动重查，未解除任何写入保护。") }
        return finderQueue.detail
    }

    var queueClear: Bool {
        queueUnavailable == nil && finderQueue.complete && !queueNeedsAttention && safetyReason == nil &&
            heldDirectoryChildren == nil && safetyChecked
    }


    func explanation(for row: CloudTransferItem) -> String {
        if let issue = syncIssues.first(where: { $0.jobID == row.id && $0.isHistorical }) { return issue.reason }
        return row.failureExplanation(repaired: UserDefaults.standard.object(forKey: "MochiMount.authRepair." + row.account) as? Date)
    }

    private func rebuildIssues(silent: Bool = false) {
        guard let account else {
            if !syncIssues.isEmpty { syncIssues = [] }
            if !clearedSyncIssues.isEmpty { clearedSyncIssues = [] }
            return
        }
        var cleared = archivedIssues[account] ?? ClearedSyncIssueLog()
        var next: [SyncIssue] = []
        let rows = issueRows
        let now = Date()
        let repaired = UserDefaults.standard.object(forKey: "MochiMount.authRepair." + account) as? Date
        var candidates = [String: FinderHistoryCandidate]()
        let authItems = rows.filter { $0.authorizationBlocked && $0.resolvedBy == nil && ($0.activityDate ?? $0.date) > (repaired ?? .distantPast) }
        if let date = cloud.authorizationFailureDate {
            let count = authItems.count
            let detail = cloud.healthMessage + (count > 0 ? tr(" 涉及 \(count) 个传输项目。") : "")
            next.append(SyncIssue(id: "authorization", name: tr("123 云盘授权"), sourceTitle: tr("连接管理"), operationTitle: tr("授权检查"),
                                  date: date, reason: detail, isAuthorization: true,
                                  eventKey: "authorization:\(date.timeIntervalSince1970)", notificationGroup: "authorization", jobID: nil))
        }
        var nativeSeen = Set<String>()
        for row in rows {
            if row.authorizationBlocked && cloud.authorizationFailureDate != nil &&
                (row.activityDate ?? row.date) > (repaired ?? .distantPast) { continue }
            let needsReview = row.needsFileReview
            let group = issueGroup(row)
            if row.isFinder && !needsReview && (row.state == .failed || row.state == .succeeded),
               !nativeSeen.insert(group).inserted { continue }
            guard row.resolvedBy == nil, row.state == .failed || needsReview else { continue }
            let id = "transfer:" + row.id.uuidString
            let event = row.issueEventKey
            let retry = row.isFinder ? row.retryKind != nil : row.canRetry
            let reveal = row.isFinder ? row.itemID != nil || row.parentID != nil : row.file != nil
            let candidate = row.historyCandidate(repaired: repaired, now: now)
            candidates[event] = candidate
            let past = candidate.flatMap { pastFinderFailures.contains($0) ? $0 : nil }
            let reason = past.map { note in
                (row.authorizationBlocked ? tr("授权已重新验证。") : "") + note.explanation
            } ?? row.failureExplanation(repaired: repaired)
            let attempt = row.refusedFolder
            next.append(SyncIssue(id: id, name: row.name, sourceTitle: row.isFinder ? tr("访达") : "MochiMount",
                                  operationTitle: issueOperation(row),
                                  date: row.date, reason: reason,
                                  canRetry: retry && (!row.isUpload || !cloud.savedReadOnly),
                                  canReveal: reveal, canOpenConflict: row.conflictItemID != nil,
                                  isHistorical: past != nil, folderAttempt: attempt,
                                  eventKey: event, notificationGroup: group, jobID: row.id))
        }
        next.sort { a, b in
            if a.isHistorical != b.isHistorical { return !a.isHistorical }
            return a.date != b.date ? a.date > b.date : a.id < b.id
        }
        // v0.2 kept the hidden event keys without the display metadata.
        let room = max(0, 400 - cleared.records.count)
        let old = next.filter { cleared.previousKeys.contains($0.eventKey) }.prefix(room)
        if !old.isEmpty {
            cleared.insert(old.map { ClearedSyncIssue($0, clearedAt: nil) })
            archivedIssues[account] = cleared
            save(archivedIssues, to: archivedIssueFile)
        }
        if clearedSyncIssues != cleared.records { clearedSyncIssues = cleared.records }
        let keys = cleared.keys
        next.removeAll { keys.contains($0.eventKey) }
        reviewPastIssues(Set(next.compactMap { candidates[$0.eventKey] }))
        if next != syncIssues {
            let previous = Set(syncIssues.map(\.notificationGroup))
            syncIssues = next
            if failureNotificationsEnabled {
                notifications.reconcile(next.filter { !$0.isHistorical }, previous: previous, account: account, silent: silent)
            }
        }
        if let selection = notificationSelection, next.contains(where: { $0.id == selection }) {
            notificationSelection = nil
            selectedIssueID = selection
        }
    }

    func clearIssues(_ events: Set<String>) {
        guard let account, cloud.savedConnectionID == account else { return }
        let current = syncIssues.filter { events.contains($0.eventKey) }
        guard !current.isEmpty else { return }
        let date = Date()
        var next = archivedIssues
        next[account, default: ClearedSyncIssueLog()].archive(current, at: date, account: account, finder: finder)
        let saved = recordStore.save(next, to: archivedIssueFile, mode: .clearIssues)
        refreshRecordProblem()
        if saved {
            archivedIssues = next
            publishJobs(silentIssues: true)
            issueActionMessage = tr("已清除 \(current.count) 项同步问题。")
        } else {
            issueActionMessage = tr("未能保存清除记录，所选问题仍保留。")
        }
    }

    func retryIssue(_ issue: SyncIssue) {
        guard issue.canRetry, let id = issue.jobID, let row = issueRows.first(where: { $0.id == id }) else { return }
        if row.isFinder {
            runIssueAction(issue, confirmation: tr("已向访达请求重试。")) { key in
                try await NativeProviderHost.retryIssue(account: key, job: id)
            }
        } else {
            retry(id)
            if jobs.first(where: { $0.id == id })?.state != .failed { issueActionMessage = tr("已加入传输队列。") }
        }
    }

    func revealIssue(_ issue: SyncIssue) {
        guard issue.canReveal, let id = issue.jobID, let row = issueRows.first(where: { $0.id == id }) else { return }
        if row.isFinder {
            runIssueAction(issue) { key in try await NativeProviderHost.revealIssue(account: key, job: id, conflict: false) }
        } else {
            do {
                var stale = false
                let path = try row.bookmark.map { try URL(resolvingBookmarkData: $0, options: [.withSecurityScope, .withoutUI],
                                                         relativeTo: nil, bookmarkDataIsStale: &stale) } ?? row.file
                guard let path else { return }
                let scoped = path.startAccessingSecurityScopedResource()
                defer { if scoped { path.stopAccessingSecurityScopedResource() } }
                guard FileManager.default.fileExists(atPath: path.path) else { throw CloudFailure(tr("源文件已移动或移除。")) }
                NSWorkspace.shared.activateFileViewerSelecting([path])
            } catch { issueActionMessage = error.localizedDescription }
        }
    }

    func conflictCredentials(for issue: SyncIssue) throws -> DAVAccessCredentials {
        guard issue.canOpenConflict, let account, account == cloud.savedConnectionID,
              cloud.nativeFinderEnabled, syncIssues.contains(where: { $0.eventKey == issue.eventKey }) else {
            throw CloudFailure(tr("账号、访达位置或同步记录已经变化，请重新打开比较窗口。"))
        }
        return try cloud.accessCredentials()
    }

    func openConflict(_ issue: SyncIssue) {
        guard issue.canOpenConflict, let id = issue.jobID else { return }
        runIssueAction(issue) { key in try await NativeProviderHost.revealIssue(account: key, job: id, conflict: true) }
    }

    private func runIssueAction(_ issue: SyncIssue, confirmation: String = "",
                                _ body: @escaping (String) async throws -> Void) {
        guard let account, issueAction == nil, syncIssues.contains(where: { $0.eventKey == issue.eventKey }) else { return }
        issueActionMessage = tr("正在请求访达…")
        issueAction = Task {
            let message: String
            do { try await body(account); message = confirmation }
            catch { message = error.localizedDescription }
            guard !Task.isCancelled, self.account == account else { return }
            issueAction = nil
            if selectedIssueID == issue.id { issueActionMessage = message }
            refreshFinderActivity()
        }
    }

    func clearIssueActionMessage() { issueActionMessage = "" }

    func copyIssueDiagnostic(_ issue: SyncIssue) {
        guard syncIssues.contains(where: { $0.eventKey == issue.eventKey }) else { return }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.3"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
        let details = tr("""
        MochiMount \(version) (\(build))
        macOS \(ProcessInfo.processInfo.operatingSystemVersionString)
        来源 \(issue.sourceTitle)
        操作 \(issue.operationTitle)
        记录时间 \(issue.date.formatted(date: .numeric, time: .standard))
        访达可定位 \(issue.canReveal)
        支持重新请求 \(issue.canRetry)
        """)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if pasteboard.setString(details, forType: .string) { issueActionMessage = tr("已复制脱敏诊断。") }
    }

    func installIssueNotifications(openBatch: @escaping () -> Void = {}, open: @escaping () -> Void) {
        notifications.openBatch = { [weak self] key, batch in
            guard let self, self.cloud.savedConnectionID == key else { return }
            self.requestedUploadBatchID = batch
            openBatch()
        }
        notifications.install { [weak self] key, issue in
            guard let self, self.cloud.savedConnectionID == key, self.failureNotificationsEnabled else { return }
            if issue == SyncIssueNotifications.queueID { self.recheckFinderQueue(); open(); return }
            if self.syncIssues.contains(where: { $0.id == issue }) { self.selectedIssueID = issue }
            else { self.notificationSelection = issue }
            self.refreshFinderActivity()
            open()
        }
        refreshNotificationStatus()
    }

    func setFailureNotificationsEnabled(_ enabled: Bool) {
        do { try cloud.setIssueNotifications(enabled) }
        catch {
            notificationStatusText = tr("无法保存通知偏好。\(error.localizedDescription)")
            return
        }
        if !enabled { notifications.clearIssues() }
        refreshNotificationStatus(requestPermission: enabled)
    }

    func refreshNotificationStatus() {
        guard notificationSettingsTask == nil else { return }
        refreshNotificationStatus(requestPermission: false)
    }

    private func refreshNotificationStatus(requestPermission: Bool) {
        notificationSettingsTask?.cancel()
        let enabled = failureNotificationsEnabled
        notificationStatusText = enabled ? tr("正在检查系统通知权限…") : tr("已关闭")
        notificationSettingsTask = Task {
            let status = await notifications.settingsText(enabled: enabled, requestPermission: requestPermission)
            guard !Task.isCancelled else { return }
            notificationSettingsTask = nil
            notificationStatusText = status
        }
    }

    func refreshCacheUsage(ifStale: Bool = false) {
        synchronizeAccount()
        if ifStale, cacheUsageTask != nil || (!cacheNeedsRefresh && combinedCacheUsage?.isPartial == false) { return }
        guard let profile = cloud.savedProfile, profile.credentialID == account else { return }
        // A pin or transfer may finish while Finder is enumerating. Coalesce a
        // burst of invalidations instead of dropping the last one or scanning in parallel.
        if cacheUsageTask != nil {
            rescanAfterCurrent = true
            return
        }
        rescanAfterCurrent = false
        let key = profile.credentialID
        let finderAvailable = cloud.nativeFinderEnabled
        cacheUsageBusy = true
        cacheUsageMessage = ""
        cacheUsageTask = Task {
            async let finder = finderAvailable ? (try? NativeProviderHost.diskUsage(account: key)) : nil
            var local: CacheDiskUsage?
            do { local = try await LocalFileCache.shared.diskUsage(account: key, endpoint: profile.endpoint, username: profile.username) }
            catch { local = nil }
            let native = await finder
            guard !Task.isCancelled, key == account else { return }
            cacheUsageTask = nil
            guard finderAvailable == cloud.nativeFinderEnabled, !rescanAfterCurrent else {
                cacheUsageBusy = false
                refreshCacheUsage()
                return
            }
            cacheUsageDate = Date()
            finderDiskUsage = native
            appDiskUsage = local
            cacheUsageBusy = false
            if local == nil || (finderAvailable && native == nil) { cacheUsageMessage = tr("部分用量暂不可读。可稍后刷新。") }
        }
    }
}

extension WorkspaceModel {
    private func observeUploadBatches(finderSnapshot: Bool = false) {
        guard let account else { return }
        let archived = archivedIssues[account]?.keys ?? []
        let observations = (managed.filter { $0.account == account } + finder).compactMap { row -> UploadBatch.Observation? in
            guard row.isUpload,
                  row.isFinder ? ["create", "createFolder", "modify"].contains(row.operation ?? "") || row.uploadConfirmation != nil
                               : row.uploadBatchID != nil else { return nil }
            let evidence = uploadStatus(for: row)
            let alert = evidence?.needsAttention == true
            let outcome = UploadBatch.Result(state: row.state, confirmed: row.uploadConfirmation != nil,
                                             needsReview: row.needsFileReview || alert,
                                             archived: !alert && (row.recoveredFailure || archived.contains(row.issueEventKey)))
            let target = row.isFinder ? (row.parentID ?? row.id.uuidString) : (row.directory?.absoluteString ?? "")
            let targetName = row.parentName ?? (row.isFinder ? tr("访达目标目录") : (
                target == cloud.savedEndpoint ? tr("授权目录") : row.directory?.lastPathComponent ?? tr("上传目录")))
            let showEvidence = outcome == .verified || alert
            let item = UploadBatch.Item(id: row.id, name: row.name, result: outcome, date: row.date,
                                        detail: showEvidence ? "" : row.message,
                                        folderID: row.isFolderTransfer ? row.itemID : nil,
                                        evidenceTitle: showEvidence ? evidence?.title : nil)
            return .init(item: item, batchID: row.uploadBatchID, target: target, targetName: targetName,
                         origin: row.isFinder ? .finder : .app, updated: row.activityDate ?? row.date, resolvedBy: row.resolvedBy)
        }
        let previous = uploadBatchHistory[account] ?? []
        var next = UploadBatch.merging(observations, into: previous, finderSnapshot: finderSnapshot,
                                       retained: batchAlerts.retainedBatchIDs(account))
        // Storage and Finder can also verify a file after its transfer row was cleared.
        let live = Set(observations.map(\.item.id))
        let archivedUploads = recentUploads.filter { !live.contains($0.id) && cloudUploadChecks[$0.id] != nil }
        for item in archivedUploads {
            guard let evidence = uploadStatus(for: item) else { continue }
            for index in next.indices {
                guard let slot = next[index].items.firstIndex(where: { $0.id == item.id }),
                      next[index].items[slot].evidenceTitle != nil else { continue }
                next[index].items[slot].evidenceTitle = evidence.title
                next[index].items[slot].result = evidence.needsAttention ? .review : .verified
            }
        }
        if next != previous {
            uploadBatchHistory[account] = next
            save(uploadBatchHistory, to: uploadBatchFile)
        }
        if uploadBatches != next { uploadBatches = next }
    }

    func retryableUploadBatchIssues(_ batch: UploadBatch) -> [SyncIssue] {
        let pending = Set(batch.items.filter { $0.result.needsAttention }.map(\.id))
        return syncIssues.filter { $0.canRetry && $0.jobID.map(pending.contains) == true }
    }

    func retryUploadBatch(_ batchID: UUID) {
        guard let account, let batch = uploadBatches.first(where: { $0.id == batchID }), !cloud.savedReadOnly else { return }
        let issues = retryableUploadBatchIssues(batch)
        guard !issues.isEmpty else { return }
        if batch.origin == .app {
            for issue in issues { if let id = issue.jobID { retry(id) } }
            return
        }
        guard issueAction == nil else { return }
        issueAction = Task {
            var requested = 0
            for issue in issues {
                guard !Task.isCancelled, self.account == account, let id = issue.jobID else { break }
                do {
                    try await NativeProviderHost.retryIssue(account: account, job: id)
                    requested += 1
                } catch { continue }
            }
            guard !Task.isCancelled, self.account == account else { return }
            issueAction = nil
            issueActionMessage = tr("已向访达请求重试 \(requested) 项。需要处理的项目仍可以在同步问题中查看。")
            refreshFinderActivity()
        }
    }
}

extension WorkspaceModel {
    private func uploadTargetURL(_ job: CloudTransferItem, endpoint: URL) -> URL? {
        if let final = job.finalUploadURL { return final }
        guard let directory = job.directory else { return nil }
        return try? DAVFiles.safeChildURL(endpoint: endpoint, directory: directory, name: job.name)
    }

    private func recentAppUpload(_ job: CloudTransferItem, endpoint: URL) -> RecentUpload? {
        guard !job.isFinder, job.canCheckUpload, let remote = uploadTargetURL(job, endpoint: endpoint),
              let bytes = job.uploadConfirmation?.bytes ?? job.totalBytes, bytes >= 0 else { return nil }
        return RecentUpload(id: job.id, name: job.uploadConfirmation?.name ?? job.name,
                            date: job.uploadConfirmation?.confirmedAt ?? job.date, bytes: bytes,
                            confirmation: job.uploadConfirmation, remote: remote)
    }

    private func mostRecent(_ uploads: [RecentUpload], now: Date = Date()) -> [RecentUpload] {
        let cutoff = now.addingTimeInterval(-7 * 24 * 60 * 60)
        var seen = Set<String>()
        var result: [RecentUpload] = []
        for item in uploads.filter({ $0.date >= cutoff }).sorted(by: { $0.date > $1.date }) {
            let key = item.finderItem.map { "finder:" + $0 } ?? item.remote.map { "app:" + $0.absoluteString }
            guard seen.insert(key ?? item.id.uuidString).inserted else { continue }
            result.append(item)
            if result.count == UploadCopyResult.limit { break }
        }
        return result
    }

    private func rememberAppUploads(_ records: [CloudTransferItem]) {
        guard let profile = cloud.savedProfile, profile.credentialID == account else { return }
        let recent = records.filter { $0.account == profile.credentialID }.compactMap { recentAppUpload($0, endpoint: profile.endpoint) }
        guard !recent.isEmpty else { return }
        let older = managedRecentUploads[profile.credentialID] ?? []
        let next = mostRecent(recent + older)
        if next != older {
            managedRecentUploads[profile.credentialID] = next
            save(managedRecentUploads, to: recentUploadFile)
        }
    }

    private func updateRecentUploads() {
        guard let profile = cloud.savedProfile, profile.credentialID == account else { return }
        let direct = managed.filter { $0.account == profile.credentialID }.compactMap { recentAppUpload($0, endpoint: profile.endpoint) }
        let native = finder.compactMap { job -> RecentUpload? in
            guard let item = job.finalFinderUploadID, let bytes = job.uploadConfirmation?.bytes ?? job.totalBytes else { return nil }
            return RecentUpload(id: job.id, name: job.uploadConfirmation?.name ?? job.name,
                                date: job.uploadConfirmation?.confirmedAt ?? job.date, bytes: bytes,
                                confirmation: job.uploadConfirmation, finderItem: item)
        }
        let next = mostRecent(direct + (managedRecentUploads[profile.credentialID] ?? []) + native)
        if next != recentUploads { recentUploads = next }
    }

    func refreshRecentUploadCopies() {
        if recentUploads.isEmpty {
            if !uploadCopyStatus.isEmpty { uploadCopyStatus = [:] }
            return
        }
        processUploadCopies(recentUploads, release: false)
    }

    func removeRecentUploadCopies(_ ids: Set<UUID>) {
        let selected = recentUploads.filter { ids.contains($0.id) && uploadCopyStatus[$0.id]?.state == .available }
        guard !selected.isEmpty else { return }
        processUploadCopies(selected, release: true)
    }

    func cancelUploadCopyVerification() {
        if releasingUploadCopies { uploadCopiesTask?.cancel() }
    }

    private func requireIdleCopy(_ item: RecentUpload, remote: URL, local: URL, credentials: DAVAccessCredentials) throws {
        try Task.checkCancellation()
        guard account == credentials.connectionID, cloud.savedConnectionID == account,
              recentUploads.contains(where: { $0.id == item.id }) else { throw UploadReleaseError.pending }
        let busy = managed.contains { job in
            guard job.account == account, job.isUpload, !job.state.isTerminal else { return false }
            return job.file?.standardizedFileURL == local.standardizedFileURL || uploadTargetURL(job, endpoint: credentials.endpoint) == remote
        }
        guard !busy else { throw UploadReleaseError.pending }
    }

    private func processUploadCopies(_ uploads: [RecentUpload], release: Bool) {
        guard let profile = cloud.savedProfile, profile.credentialID == account, uploadCopiesTask == nil else { return }
        let enabled = cloud.nativeFinderEnabled
        let run = UUID()
        uploadCopiesRun = run
        uploadCopiesBusy = true
        releasingUploadCopies = release
        if release { uploadCopySummary = "" }
        uploadCopiesTask = Task {
            let key = profile.credentialID
            var all: [UploadCopyResult] = []
            if !release {
                all = await Self.readFinderCopies(account: key, ids: uploads.filter(\.isFinder).map(\.id), enabled: enabled, release: false)
            }
            for item in uploads where release || !item.isFinder {
                guard !Task.isCancelled, account == key, cloud.savedConnectionID == key else { break }
                if release { uploadCopySummary = tr("正在校验 \(all.count + 1)/\(uploads.count) · \(item.name)") }
                do {
                    let status: UploadCopyResult
                    if item.isFinder {
                        let result = await Self.readFinderCopies(account: key, ids: [item.id], enabled: enabled, release: true)
                        guard let first = result.first else { throw CloudFailure(tr("访达未返回处理结果。")) }
                        status = first
                    } else {
                        guard let remote = item.remote else { throw UploadReleaseError.noBaseline }
                        var verification: UploadReleaseVerification?
                        if release {
                            let c = try cloud.accessCredentials()
                            let proof: UploadFingerprint?
                            if let saved = item.confirmation?.fingerprint { proof = saved }
                            else {
                                let target = FinderVerificationTarget(remote: remote, baseline: nil, previousPath: nil, firstMovedAt: nil, lastMovedAt: nil)
                                let saved = try AppUploadBaselines().latest(for: target, account: key)
                                proof = saved?.uploadedAt == item.confirmation?.confirmedAt ? saved?.fingerprint : nil
                            }
                            verification = try UploadReleaseVerification(remote: remote, credentials: c, receipt: item.confirmation, fingerprint: proof)
                        }
                        let receipt = verification
                        status = try await LocalFileCache.shared.recentUploadCopy(id: item.id, remote: remote, account: key,
                            endpoint: profile.endpoint, username: profile.username, verify: verification) { local in
                                guard let receipt else { return }
                                try await self.requireIdleCopy(item, remote: remote, local: local, credentials: receipt.credentials)
                            }
                    }
                    guard uploadCopiesRun == run, account == key, cloud.savedConnectionID == key else { return }
                    if Task.isCancelled, status.state != .released { break }
                    all.append(status)
                    if release {
                        uploadCopyStatus[item.id] = status
                        if status.state == .released {
                            recordCheck(.init(result: .contentMatched, checkedAt: Date(), name: item.name), for: item.id)
                        } else if let check = status.cloudCheck { recordCheck(check, for: item.id) }
                    }
                } catch {
                    guard !Task.isCancelled, account == key else { break }
                    if case UploadReleaseError.cloudMismatch = error {
                        recordCheck(.init(result: .contentMismatch, checkedAt: Date(), name: item.name), for: item.id)
                    }
                    let status = UploadCopyResult(id: item.id, state: .protected, message: error.localizedDescription)
                    all.append(status)
                    if release { uploadCopyStatus[item.id] = status }
                }
            }
            guard uploadCopiesRun == run, account == key, cloud.savedConnectionID == key else { return }
            uploadCopiesTask = nil
            uploadCopiesBusy = false
            releasingUploadCopies = false
            let wasNew = !Set(recentUploads.map(\.id)).isSubset(of: Set(uploads.map(\.id)))
            var next = uploadCopyStatus
            for item in all { next[item.id] = item }
            let inScope = Set(recentUploads.map(\.id))
            uploadCopyStatus = next.filter { inScope.contains($0.key) }
            if release {
                let done = all.filter { $0.state == .released }.count
                let alreadyCloud = all.filter { $0.state == .cloudOnly }.count
                let left = all.count - done - alreadyCloud
                var summary = [tr("已校验并释放 \(done) 个本机副本")]
                if Task.isCancelled { summary.append(tr("已取消，\(uploads.count - all.count) 项未返回结果，可刷新确认")) }
                if alreadyCloud > 0 { summary.append(tr("\(alreadyCloud) 个已是仅云端")) }
                if left > 0 { summary.append(tr("\(left) 个暂未释放")) }
                uploadCopySummary = summary.joined(separator: tr(" · "))
                refreshCacheUsage()
                NotificationCenter.default.post(name: .init("KCloudOfflineFilesChanged"), object: nil)
            } else if wasNew {
                refreshRecentUploadCopies()
            }
        }
    }

    private static func readFinderCopies(account: String, ids: [UUID], enabled: Bool, release: Bool) async -> [UploadCopyResult] {
        guard !ids.isEmpty else { return [] }
        guard enabled else {
            return ids.map { .init(id: $0, state: .unavailable, message: tr("访达位置未启用。")) }
        }
        do { return try await NativeProviderHost.uploadCopies(account: account, ids: ids, release: release) }
        catch { return ids.map { .init(id: $0, state: .unavailable, message: error.localizedDescription) } }
    }

    func uploadStatus(for item: CloudTransferItem) -> UploadStatus? {
        guard item.isUpload, item.state == .succeeded, item.account == account else { return nil }
        return UploadStatus(receipt: item.uploadConfirmation, check: cloudUploadChecks[item.id])
    }

    func uploadStatus(for item: RecentUpload) -> UploadStatus? {
        UploadStatus(receipt: item.confirmation, check: cloudUploadChecks[item.id])
    }

    func recordContentCheck(target: FinderVerificationTarget, account key: String, baseline: UploadBaseline,
                            readback: UploadFingerprint) {
        guard key == account, key == cloud.savedConnectionID else { return }
        // A path or name alone is insufficient after a rename, replacement, or account switch.
        let match = recentUploads.first { item in
            if item.isFinder {
                return target.itemID != nil && item.finderItem == target.itemID &&
                    baseline == target.baseline && item.confirmation?.fingerprint == baseline.fingerprint &&
                    item.date >= baseline.uploadedAt
            }
            return item.date == baseline.uploadedAt && (item.remote == target.remote || item.remote == target.previousPath)
        }
        guard let match else { return }
        recordCheck(.init(result: readback == baseline.fingerprint ? .contentMatched : .contentMismatch,
                          checkedAt: Date(), name: match.name), for: match.id)
    }

    private func saveUploadChecks() {
        guard let account else { return }
        // The provider retains up to 400 upload receipts and our managed history keeps 100.
        // Keep a margin for release checks and older active batches without growing forever.
        if cloudUploadChecks.count > 700 {
            let newest = cloudUploadChecks.sorted { $0.value.checkedAt > $1.value.checkedAt }.prefix(650)
            cloudUploadChecks = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
        checkHistory[account] = cloudUploadChecks
        save(checkHistory, to: uploadCheckFile)
    }

    private func recordCheck(_ result: UploadCloudCheck, for id: UUID) {
        guard account != nil, account == cloud.savedConnectionID else { return }
        cloudUploadChecks[id] = result.superseding(cloudUploadChecks[id])
        saveUploadChecks()
        observeUploadBatches()
    }

    private func trackReconnection() {
        defer { previousHealth = cloud.connectionHealth }
        if previousHealth != cloud.connectionHealth, cloud.connectionHealth == .offline {
            publishJobs(telemetryOnly: true)
        }
        if cloud.connectionHealth == .healthy && previousHealth != .healthy {
            if previousHealth == .offline || previousHealth == .recovering || previousHealth == .needsAttention {
                probeFinderQueue(explicit: true)
            }
            scheduleRecoveredChecks()
        }
    }

    private func scheduleRecoveredChecks() {
        guard cloud.connectionHealth == .healthy else { return }
        // Only lightweight metadata checks. Never retry a known mismatch or silently download bytes.
        rechecks = receiptBackoff.page(ids: jobs.filter(\.canCheckUpload).map(\.id) + recentUploads.map(\.id),
                                       checks: cloudUploadChecks, at: Date())
        nextRefill = Date().addingTimeInterval(rechecks.isEmpty ? 20 : 2)
    }

    private func retryRecoveredCheck() {
        guard !preparingForQuit, !cloud.isBusy, checkingUploadIDs.isEmpty, Date() >= nextAutoCheck,
              !NetworkPolicy.shared.deferBackground, cloud.connectionHealth == .healthy, cloud.readyForManagedUpload else { return }
        if rechecks.isEmpty && Date() >= nextRefill { scheduleRecoveredChecks() }
        guard !rechecks.isEmpty else { return }
        let id = rechecks.removeFirst()
        guard cloudUploadChecks[id]?.failure == .transient else { return }
        receiptBackoff.sent(id, at: Date())
        nextAutoCheck = Date().addingTimeInterval(2)
        checkCloudUpload(id)
    }

    func runNow(_ id: UUID) {
        guard let index = managedIndex(id), managed[index].state == .queued else { return }
        managed[index].notBefore = nil
        saveHistory(); publishJobs(); startNext()
    }

    func checkCloudUpload(_ id: UUID) {
        guard let key = account else { return }
        let job = jobs.first(where: { $0.id == id && $0.canCheckUpload })
        let recent = recentUploads.first { $0.id == id }
        guard let bytes = job?.uploadConfirmation?.bytes ?? job?.totalBytes ?? recent?.bytes,
              checkingUploadIDs.insert(id).inserted else { return }
        let isFinder = job?.isFinder ?? recent?.isFinder ?? false
        let receipt = job?.uploadConfirmation ?? recent?.confirmation
        let session = checkSession
        Task {
            var result: UploadCloudCheck
            do {
                if !cloud.readyForManagedUpload {
                    result = .init(result: .unavailable, checkedAt: Date(), name: nil,
                                   failure: cloud.connectionHealth == .needsAttention ? .authorization : .transient)
                } else if isFinder {
                    result = try await NativeProviderHost.checkUpload(account: key, id: id)
                } else {
                    let credentials = try cloud.accessCredentials()
                    let location = job.flatMap { uploadTargetURL($0, endpoint: credentials.endpoint) } ?? recent?.remote
                    guard credentials.connectionID == key, let remote = location else {
                        throw CloudFailure(tr("无法定位本次上传的最终地址。"))
                    }
                    let actual = try await DAVFiles.metadata(at: remote, credentials: credentials, timeout: 18)
                    result = UploadCloudCheck.compare(actual, expectedBytes: bytes, initial: receipt)
                    if result.result == .unavailable { result.failure = .incomplete }
                }
            } catch { result = .failed(error, finder: isFinder) }
            guard checkSession == session, account == key, cloud.savedConnectionID == key else { return }
            checkingUploadIDs.remove(id)
            guard jobs.contains(where: { $0.id == id && $0.canCheckUpload && $0.uploadConfirmation == receipt }) ||
                    recentUploads.contains(where: { $0.id == id && $0.confirmation == receipt }) else { return }
            recordCheck(result, for: id)
        }
    }
}

extension WorkspaceModel {
    func dropEndpoint(account: String) throws -> URL {
        guard !cloud.isBusy else { throw CloudFailure(tr("连接设置正在更新，请稍后再试。")) }
        guard cloud.savedConnectionID == account, let endpoint = cloud.savedProfile?.endpoint,
              cloud.nativeFinderEnabled, !cloud.savedReadOnly, cloud.actualReadOnly != true else {
            throw CloudFailure(tr("当前云盘未启用、只读或账号已切换，请重新选择投递位置。"))
        }
        return endpoint
    }

    func recordFolderUpdate(_ entry: DAVEntry, proof: UploadFingerprint, batch: UUID, account key: String, verified: Bool = false) throws {
        guard cloud.savedConnectionID == key else { return }
        var confirmation = UploadConfirmation(entry)
        if verified { confirmation?.contentVerifiedAt = Date() }
        confirmation?.fingerprint = proof
        let item = CloudTransferItem(name: entry.name, bytesDone: proof.bytes, totalBytes: proof.bytes,
                                     state: .succeeded, direction: "upload", uploadConfirmation: confirmation,
                                     finalUploadURL: entry.url, uploadBatchID: batch, account: key)
        managed.insert(item, at: 0)
        rememberAppUploads([item])
        saveHistory()
        publishJobs()
        try AppUploadBaselines().save(proof, remote: entry.url, account: key, at: confirmation?.confirmedAt ?? Date())
    }

    func dropCredentials(account: String) throws -> DAVAccessCredentials {
        let endpoint = try dropEndpoint(account: account)
        let credentials = try cloud.accessCredentials()
        guard credentials.connectionID == account, credentials.endpoint == endpoint else { throw DAVFileError.stale }
        return credentials
    }

    func validateDropDomain(account: String, root: URL) async throws {
        _ = try dropEndpoint(account: account)
        let state = try await NativeProviderHost.state(account: account)
        _ = try dropEndpoint(account: account)
        guard state.enabled, let live = state.root,
              live.standardizedFileURL.path == root.standardizedFileURL.path else {
            throw CloudFailure(tr("访达位置已更换或停用，请重新选择投递位置。"))
        }
    }
}
