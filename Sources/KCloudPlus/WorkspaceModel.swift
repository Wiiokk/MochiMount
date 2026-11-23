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
    var isUpload: Bool { true }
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
    var hasManagedWork: Bool { managed.contains { $0.state == .queued || $0.state == .running } }

    func cancelManagedForQuit() async {
        for index in managed.indices where managed[index].state == .queued {
            managed[index].state = .cancelled
            managed[index].message = "退出前已取消。"
        }
        let current = runner
        current?.cancel()
        saveHistory(); publishJobs()
        await current?.value
    }

    var activeUploadCount: Int { jobs.filter { $0.state == .running }.count }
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
                    item.message = "上次运行已结束。请核对云端目标后点击重试。"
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
            self?.readFinderActivity()
        }.store(in: &subscriptions)
    }

    private func synchronizeAccount() {
        let new = cloud.savedConnectionID
        guard new != account else { return }
        let prior = account
        account = new
        listingID = UUID()
        listing?.cancel(); quotaTask?.cancel(); mutation?.cancel(); runner?.cancel()
        if let prior {
            // Tasks from a removed or replaced profile must never run on another account.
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
            CloudTransferItem(name: file.lastPathComponent, bookmark: try? file.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess], includingResourceValuesForKeys: nil, relativeTo: nil), file: file, directory: dir, account: key)
        }
        managed.insert(contentsOf: new.reversed(), at: 0)
        saveHistory(); publishJobs(); startNext()
    }

    func retry(_ id: UUID) { retry(id, as: nil) }
    func retry(_ id: UUID, as name: String) { retry(id, as: Optional(name)) }
    private func retry(_ id: UUID, as name: String?) {
        guard !cloud.savedReadOnly, let index = managed.firstIndex(where: { $0.id == id && $0.account == account }),
              [.failed, .cancelled].contains(managed[index].state) else { return }
        if let name { managed[index].name = name }
        managed[index].bytesDone = 0; managed[index].state = .queued; managed[index].message = ""
        saveHistory(); publishJobs(); startNext()
    }

    func cancel(_ id: UUID) {
        guard let index = managed.firstIndex(where: { $0.id == id && $0.account == account }) else { return }
        if runningID == id {
            managed[index].message = "正在取消并检查临时文件…"
            runner?.cancel()
        } else if managed[index].state == .queued {
            managed[index].state = .cancelled
            managed[index].message = "已从等待队列取消。"
        }
        saveHistory(); publishJobs()
    }

    private func startNext() {
        guard runner == nil, let job = managed.last(where: { $0.account == account && $0.state == .queued }),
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
                try await ManagedUpload.send(file: source, name: job.name, directory: dir, credentials: c, attempt: attempt) { [weak self] done, total in
                    Task { @MainActor in self?.update(job.id) { item in
                        guard item.state == .running else { return }
                        item.bytesDone = max(item.bytesDone, done)
                        item.totalBytes = total >= 0 ? total : nil
                    } }
                }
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

    private func update(_ id: UUID, _ action: (inout CloudTransferItem) -> Void) {
        guard let index = managed.firstIndex(where: { $0.id == id }) else { return }
        action(&managed[index]); publishJobs()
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
        jobs = (managed.filter { $0.account == account } + finder).sorted { $0.date > $1.date }
    }

    func refreshFinderActivity() {
        activitySchedule.requestRefresh()
        readFinderActivity()
    }

    private func readFinderActivity(onNotification: Bool = false) {
        guard let key = account, cloud.isMounted, cloud.nativeFinderEnabled,
              activitySchedule.begin(at: Date(), notified: onNotification, inFlight: activityPoll != nil,
                                     uploading: activeUploadCount > 0) else { return }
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
            CloudTransferItem(id: $0.id, name: $0.name, bytesDone: $0.done, totalBytes: $0.total, state: $0.state,
                              message: $0.message, date: Date(timeIntervalSince1970: $0.started / 1000),
                              isFinder: true, account: key)
        }
        publishJobs()
    }
}
