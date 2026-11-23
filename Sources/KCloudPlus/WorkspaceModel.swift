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

enum CloudTransferState: String, Codable { case queued, running, succeeded, failed, cancelled }

struct CloudTransferItem: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var bytesDone: Int64 = 0
    var totalBytes: Int64?
    var state: CloudTransferState = .queued
    var message = ""
    var date = Date()
    var isFinder = false
    var direction: String?
    var isUpload: Bool { direction != "download" }
    var speedBytesPerSecond: Double?
    var estimatedSecondsRemaining: Double?
    fileprivate var supportsDownloadCancellation = false
    var canCancel: Bool { !isFinder && (isUpload || supportsDownloadCancellation) && (state == .running || state == .queued) }
    var canRetry: Bool { !isFinder && isUpload && (state == .failed || state == .cancelled) }

    // Measured rates and running task handles are valid only in this process and attempt.
    private enum CodingKeys: String, CodingKey {
        case id, name, bytesDone, totalBytes, state, message, date, isFinder, direction, attempt, bookmark, file, directory, account
    }
    fileprivate var attempt: UUID?
    fileprivate var bookmark: Data?
    fileprivate var file: URL?
    fileprivate var directory: URL?
    fileprivate var account: String
}

private struct FinderActivity: Decodable {
    let id: UUID
    let name: String
    let done: Int64
    let total: Int64?
    let state: CloudTransferState
    let message: String
    let started: Double
    let direction: String?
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

    mutating func requestRefresh() { next = .distantPast }

    mutating func begin(at now: Date, notified: Bool, inFlight: Bool, uploading: Bool) -> Bool {
        // A short upload can finish during an idle poll. Keep its wake-up for the next timer tick.
        if notified { next = min(next, nextNotification) }
        guard !inFlight, now >= next else { return false }
        nextNotification = now.addingTimeInterval(0.8)
        next = now.addingTimeInterval(uploading ? 1 : 15)
        return true
    }
}

@MainActor
final class WorkspaceModel: ObservableObject {
    @Published private(set) var entries: [CloudRemoteEntry] = []
    @Published private(set) var breadcrumbs: [CloudBreadcrumb] = []
    @Published private(set) var isListing = false
    @Published private(set) var listingMessage = ""
    @Published private(set) var openCapacitySummary = ""
    @Published private(set) var openCapacityBusy = false
    @Published private(set) var usedBytes: Int64?
    @Published private(set) var availableBytes: Int64?
    @Published private(set) var jobs: [CloudTransferItem] = []
    @Published private var isMutating = false
    var busy: Bool { isListing || isMutating || cloud.isBusy }
    var hasManagedWork: Bool { !downloads.isEmpty || managed.contains { $0.state == .queued || $0.state == .running } }

    func cancelManagedForQuit() async {
        for index in managed.indices where managed[index].state == .queued {
            managed[index].state = .cancelled
            managed[index].message = "退出前已取消。"
        }
        let current = runner
        current?.cancel()
        let pendingDownloads = Array(downloads.keys)
        for key in pendingDownloads { requestCancellation(key) }
        saveHistory(); publishJobs()
        await current?.value
        for key in pendingDownloads where downloads[key] != nil {
            await withCheckedContinuation { downloads[key]?.waiters.append($0) }
        }
    }

    var uploadRateHistory: [Double?] { rateHistory.values(upload: true, at: ProcessInfo.processInfo.systemUptime) }
    var downloadRateHistory: [Double?] { rateHistory.values(upload: false, at: ProcessInfo.processInfo.systemUptime) }
    var activeTransferCount: Int { jobs.filter { $0.state == .running }.count }
    var activeUploadCount: Int { jobs.filter { $0.state == .running && $0.isUpload }.count }
    var activeDownloadCount: Int { jobs.filter { $0.state == .running && !$0.isUpload }.count }
    var currentProgress: Double? {
        let active = jobs.filter { $0.state == .running }
        guard !active.isEmpty, active.allSatisfy({ ($0.totalBytes ?? 0) > 0 }) else { return nil }
        let total = active.reduce(0.0) { $0 + Double($1.totalBytes ?? 0) }
        let done = active.reduce(0.0) { $0 + Double($1.bytesDone) }
        return min(1, done / total)
    }

    private let cloud: CloudModel
    private let historyFile: URL
    private var account: String?
    private var managed: [CloudTransferItem] = []
    private var finder: [CloudTransferItem] = []
    private var runner: Task<Void, Never>?
    private var runningID: UUID?
    private struct DownloadKey: Hashable {
        let account: String
        let id: UUID
    }
    private struct DownloadLifetime {
        var cancel: (@MainActor () -> Void)?
        var waiters: [CheckedContinuation<Void, Never>] = []
    }
    private var downloads: [DownloadKey: DownloadLifetime] = [:]
    private var meters: [TransferSampleKey: TransferRateMeter] = [:]
    private var rateHistory = TransferRateHistory()
    private var listing: Task<Void, Never>?
    private var mutation: Task<Void, Never>?
    private var quotaTask: Task<Void, Never>?
    private var lastQuota: Date?
    private var listingID = UUID()
    private var subscriptions = Set<AnyCancellable>()
    private var activityPoll: Task<Void, Never>?
    private var lastActivity = Data()
    private var activitySchedule = FinderActivityPollSchedule()
    init(cloud: CloudModel, historyFile: URL? = nil) {
        self.cloud = cloud
        self.historyFile = historyFile ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("KCloud+/uploads.json")
        if let data = try? Data(contentsOf: self.historyFile),
           let stored = try? JSONDecoder().decode([CloudTransferItem].self, from: data) {
            managed = stored.filter { !$0.isFinder }.map {
                var item = $0
                if item.state == .running || item.state == .queued {
                    item.state = .failed
                    item.message = item.isUpload ? "上次运行已结束。请核对云端目标后点击重试。" : "上次下载已中断，可在文件浏览或离线库中重新下载。"
                    if let attempt = item.attempt {
                        item.message += "如有残留暂存，请检查 \(ManagedUpload.stagingName(for: attempt))。"
                    }
                }
                return item
            }
        }
        synchronizeAccount()
        cloud.objectWillChange.debounce(for: .milliseconds(30), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.synchronizeAccount() }.store(in: &subscriptions)
        DistributedNotificationCenter.default().publisher(for: .init("app.kcloudplus.desktop.upload-changed"))
            .receive(on: RunLoop.main).sink { [weak self] _ in self?.readFinderActivity(onNotification: true) }
            .store(in: &subscriptions)
        Timer.publish(every: 0.6, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            guard let self else { return }
            if self.jobs.contains(where: { $0.speedBytesPerSecond != nil }) { self.publishJobs() }
            if self.rateHistory.sample(jobs: self.jobs, at: ProcessInfo.processInfo.systemUptime) {
                self.objectWillChange.send()
            }
            self.readFinderActivity()
        }.store(in: &subscriptions)
    }

    private func synchronizeAccount() {
        let new = cloud.savedConnectionID
        guard new != account else { return }
        let prior = account
        account = new
        meters.removeAll()
        rateHistory = TransferRateHistory()
        listingID = UUID()
        listing?.cancel(); quotaTask?.cancel(); mutation?.cancel(); runner?.cancel()
        if let prior {
            // Tasks from a removed or replaced profile must never run on another account.
            // The row disappears for the new account, but cancellation and cleanup still belong to the old task.
            for key in downloads.keys.filter({ $0.account == prior }) { requestCancellation(key) }
            managed.removeAll { $0.account == prior }
            saveHistory()
        }
        isListing = false; isMutating = false
        entries = []; finder = []; listingMessage = ""; openCapacitySummary = ""; openCapacityBusy = false
        usedBytes = nil; availableBytes = nil; lastQuota = nil
        activityPoll?.cancel()
        lastActivity = Data()
        activitySchedule.requestRefresh()
        if new != nil, let url = URL(string: cloud.savedEndpoint) {
            breadcrumbs = [CloudBreadcrumb(url: url, name: "授权目录")]
        } else { breadcrumbs = [] }
        publishJobs()
    }

    func refresh() {
        synchronizeAccount()
        guard !isMutating, let path = breadcrumbs.last?.url, let key = account else { return }
        listing?.cancel()
        let ticket = UUID()
        listingID = ticket
        isListing = true
        listingMessage = ""
        listing = Task {
            defer { if listingID == ticket { isListing = false } }
            do {
                let c = try cloud.accessCredentials()
                let list = try await DAVFiles.list(endpoint: c.endpoint, username: c.username, password: c.password, directory: path)
                guard !Task.isCancelled, listingID == ticket, cloud.savedConnectionID == key else { return }
                entries = list.map(CloudRemoteEntry.init(remote:))
                if lastQuota.map({ Date().timeIntervalSince($0) > 60 }) ?? true { fetchQuota(c) }
            } catch {
                guard !Task.isCancelled, listingID == ticket else { return }
                listingMessage = "目录读取失败。\(error.localizedDescription)"
            }
        }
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
                    value.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "未提供"
                }
                openCapacitySummary = "已用  \(bytes(result.used))\n永久空间  \(bytes(result.permanent))\n临时空间  \(bytes(result.temporary))\n查询时间  \(Date().formatted(date: .abbreviated, time: .shortened))"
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
            try await DAVFiles.createFolder(endpoint: c.endpoint, username: c.username, password: c.password, directory: path, name: name)
        }
    }

    func delete(_ entry: CloudRemoteEntry) {
        guard entries.contains(entry) else { return }
        mutate { _, c in
            try await DAVFiles.delete(endpoint: c.endpoint, username: c.username, password: c.password, entry: entry.remote)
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

    func upload(_ urls: [URL]) {
        synchronizeAccount()
        guard !cloud.savedReadOnly, let key = account, let dir = breadcrumbs.last?.url else { return }
        let new = urls.filter(\.isFileURL).map { file in
            CloudTransferItem(name: file.lastPathComponent, direction: "upload", bookmark: try? file.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess], includingResourceValuesForKeys: nil, relativeTo: nil), file: file, directory: dir, account: key)
        }
        managed.insert(contentsOf: new.reversed(), at: 0)
        saveHistory(); publishJobs(); startNext()
    }

    func retry(_ id: UUID) { retry(id, as: nil) }
    func retry(_ id: UUID, as name: String) { retry(id, as: Optional(name)) }
    private func retry(_ id: UUID, as name: String?) {
        guard !cloud.savedReadOnly, let index = managed.firstIndex(where: { $0.id == id && $0.account == account }),
              managed[index].canRetry else { return }
        if let name { managed[index].name = name }
        managed[index].bytesDone = 0; managed[index].state = .queued; managed[index].message = ""
        saveHistory(); publishJobs(); startNext()
    }

    func cancel(_ id: UUID) {
        guard let index = managed.firstIndex(where: { $0.id == id && $0.account == account }) else { return }
        if !managed[index].isUpload {
            let key = DownloadKey(account: managed[index].account, id: id)
            guard managed[index].state == .running, downloads[key]?.cancel != nil else { return }
            managed[index].message = "正在取消下载…"
            requestCancellation(key)
        } else if runningID == id {
            managed[index].message = "正在取消并检查临时文件…"
            runner?.cancel()
        } else if managed[index].state == .queued {
            managed[index].state = .cancelled
            managed[index].message = "已从等待队列取消。"
        }
        saveHistory(); publishJobs()
    }

    private func startNext() {
        guard runner == nil, let job = managed.last(where: { $0.account == account && $0.isUpload && $0.state == .queued }),
              let file = job.file, let dir = job.directory else { return }
        runningID = job.id
        let attempt = UUID()
        update(job.id) { $0.state = .running; $0.attempt = attempt }
        saveHistory()
        runner = Task { [self] in
            defer {
                runningID = nil; runner = nil
                saveHistory(); publishJobs(); startNext()
            }
            do {
                try Task.checkCancellation()
                guard !cloud.savedReadOnly else { throw CloudFailure("已启用只读模式。") }
                let c = try cloud.accessCredentials()
                guard c.connectionID == job.account else { throw CloudFailure("原连接已更改。") }
                var stale = false
                let source: URL
                if let bookmark = job.bookmark {
                    source = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
                } else { source = file }
                let accessing = source.startAccessingSecurityScopedResource()
                defer { if accessing { source.stopAccessingSecurityScopedResource() } }
                if stale, let renewed = try? source.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess], includingResourceValuesForKeys: nil, relativeTo: nil) {
                    update(job.id) { $0.bookmark = renewed }
                }
                try await sendUpload(job: job, file: source, directory: dir, credentials: c, attempt: attempt)
                update(job.id) { item in
                    item.state = .succeeded
                    if let total = item.totalBytes { item.bytesDone = total }
                    item.message = "服务器已确认目标文件及其大小。"
                }
                if dir == breadcrumbs.last?.url && !isMutating && cloud.savedConnectionID == c.connectionID { lastQuota = nil; refresh() }
            } catch {
                update(job.id) { item in
                    if error is CancellationError {
                        item.state = .cancelled; item.message = "上传已取消。"
                    } else {
                        item.state = .failed; item.message = error.localizedDescription
                    }
                }
            }
        }
    }

    private func sendUpload(job: CloudTransferItem, file: URL, directory: URL, credentials: DAVAccessCredentials, attempt: UUID) async throws {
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
        do {
            try await ManagedUpload.send(file: file, name: job.name, directory: directory, credentials: credentials,
                                         attempt: attempt) { done, total in producer.yield((done, total)) }
        } catch {
            producer.finish()
            await observer.value
            throw error
        }
        producer.finish()
        // Publish the final byte acknowledgement before the row becomes terminal.
        await observer.value
    }

    private func update(_ id: UUID, _ action: (inout CloudTransferItem) -> Void) {
        guard let index = managed.firstIndex(where: { $0.id == id }) else { return }
        action(&managed[index]); publishJobs()
    }

    func recordDownload(id: UUID, account key: String, name: String, state: CloudTransferState, bytesDone: Int64,
                        totalBytes: Int64?, message: String = "") {
        synchronizeAccount()
        let transfer = DownloadKey(account: key, id: id)
        if state != .running && state != .queued { releaseDownload(transfer) }
        guard key == account, !name.isEmpty, state != .queued else { return }
        let existing = managed.firstIndex { $0.id == id && $0.account == key && !$0.isUpload }
        if let existing, managed[existing].state != .running { return }
        let index: Int
        if let existing { index = existing }
        else {
            managed.insert(CloudTransferItem(id: id, name: name, state: .running, direction: "download", account: key), at: 0)
            index = 0
        }
        managed[index].bytesDone = max(managed[index].bytesDone, bytesDone)
        if let totalBytes, totalBytes >= 0 { managed[index].totalBytes = totalBytes }
        managed[index].state = state
        if !message.isEmpty { managed[index].message = message }
        if state == .running, downloads[transfer] == nil { downloads[transfer] = DownloadLifetime() }
        if existing == nil || state != .running { saveHistory() }
        publishJobs()
    }

    func finishCancelledDownloadIfActive(id: UUID, account: String, name: String) {
        let key = DownloadKey(account: account, id: id)
        guard downloads[key] != nil else { return }
        let previous = managed.first { $0.id == id && $0.account == account && !$0.isUpload }
        recordDownload(id: id, account: account, name: name, state: .cancelled,
                       bytesDone: previous?.bytesDone ?? 0, totalBytes: previous?.totalBytes, message: "已取消下载")
    }

    func registerDownloadCancellation(id: UUID, cancel: @escaping @MainActor () -> Void) {
        guard let account else { return }
        let key = DownloadKey(account: account, id: id)
        guard downloads[key] != nil else { return }
        downloads[key]?.cancel = cancel
        publishJobs()
    }

    private func requestCancellation(_ key: DownloadKey) {
        let action = downloads[key]?.cancel
        downloads[key]?.cancel = nil
        action?()
    }

    private func releaseDownload(_ key: DownloadKey) {
        downloads.removeValue(forKey: key)?.waiters.forEach { $0.resume() }
    }

    private func saveHistory() {
        var retained = 0
        managed = managed.filter { item in
            if item.state == .running || item.state == .queued { return true }
            retained += 1; return retained <= 100
        }
        do {
            let parent = historyFile.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(managed).write(to: historyFile, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: historyFile.path)
        } catch { listingMessage = "无法保存本地传输记录。\(error.localizedDescription)" }
    }

    private func publishJobs() {
        let now = ProcessInfo.processInfo.systemUptime
        let rows = managed.filter { $0.account == account } + finder
        var active: [TransferSampleKey: TransferRateMeter] = [:]
        let next = rows.map { row -> CloudTransferItem in
            guard row.state == .running else { return row }
            var item = row
            let key = TransferSampleKey(item)
            var meter = meters[key] ?? TransferRateMeter(bytes: item.bytesDone, at: now)
            meter.observe(bytes: item.bytesDone, at: now)
            (item.speedBytesPerSecond, item.estimatedSecondsRemaining) = meter.estimates(total: item.totalBytes, at: now)
            active[key] = meter
            item.supportsDownloadCancellation = !item.isFinder && !item.isUpload && downloads[DownloadKey(account: item.account, id: item.id)]?.cancel != nil
            return item
        }.sorted { $0.date > $1.date }
        meters = active
        if jobs != next { jobs = next }
    }

    func refreshFinderActivity() {
        activitySchedule.requestRefresh()
        readFinderActivity()
    }

    private func readFinderActivity(onNotification: Bool = false) {
        guard let key = account, cloud.isMounted, cloud.nativeFinderEnabled,
              activitySchedule.begin(at: Date(), notified: onNotification, inFlight: activityPoll != nil,
                                     uploading: finder.contains { $0.state == .running }) else { return }
        activityPoll = Task {
            defer { activityPoll = nil }
            guard let bytes = try? await NativeProviderHost.activity(account: key), !Task.isCancelled,
                  key == account, bytes != lastActivity, let activity = try? JSONDecoder().decode([FinderActivity].self, from: bytes) else { return }
            lastActivity = bytes
            updateFinder(activity, account: key)
        }
    }

    private func updateFinder(_ activity: [FinderActivity], account key: String) {
        finder = activity.map {
            CloudTransferItem(id: $0.id, name: $0.name, bytesDone: max(0, $0.done), totalBytes: $0.total.flatMap { $0 >= 0 ? $0 : nil }, state: $0.state,
                              message: $0.message, date: Date(timeIntervalSince1970: $0.started / 1000),
                              isFinder: true, direction: $0.direction, account: key)
        }
        publishJobs()
    }
}
