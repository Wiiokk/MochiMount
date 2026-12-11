import AppKit
import Combine
import Foundation

struct CloudFolderScan {
    var fileCount = 0
    var directoryCount = 0
    var bytes: Int64 = 0
    var exceedsRange = false
    var unknownSizes = 0
    var unreadable = 0
    var largest: [DAVEntry] = []
    var subfolders: [URL: Int64] = [:]

    static func walk(_ root: URL, list: (URL) async throws -> [DAVEntry],
                     report: @MainActor (Self) -> Void) async throws -> Self {
        var result = Self()
        var queue: [(URL, URL?)] = [(root, nil)]
        var visited: Set<URL> = [root.standardized]
        var cursor = 0
        while cursor < queue.count {
            try Task.checkCancellation()
            let (folder, parentGroup) = queue[cursor]
            cursor += 1
            let entries: [DAVEntry]
            do { entries = try await list(folder) }
            catch {
                try Task.checkCancellation()
                if cursor == 1 { throw error }
                result.unreadable += 1
                await report(result)
                continue
            }
            for entry in entries {
                try Task.checkCancellation()
                guard visited.insert(entry.url.standardized).inserted else { continue }
                if entry.isDirectory {
                    let group = parentGroup ?? entry.url
                    if result.subfolders[group] == nil { result.subfolders[group] = 0 }
                    result.directoryCount += 1
                    queue.append((entry.url, group))
                } else {
                    result.fileCount += 1
                    guard let size = entry.size, size >= 0 else { result.unknownSizes += 1; continue }
                    let total = result.bytes.addingReportingOverflow(size)
                    result.exceedsRange = result.exceedsRange || total.overflow
                    result.bytes = total.overflow ? .max : total.partialValue
                    if let group = parentGroup {
                        let subtotal = result.subfolders[group, default: 0].addingReportingOverflow(size)
                        result.subfolders[group] = subtotal.overflow ? .max : subtotal.partialValue
                    }
                    if result.largest.count < 12 || size >= result.largest.last?.size ?? 0 {
                        result.largest.append(entry)
                        result.largest.sort { ($0.size ?? 0, $0.name) > ($1.size ?? 0, $1.name) }
                        if result.largest.count > 12 { result.largest.removeLast() }
                    }
                }
            }
            await report(result)
        }
        return result
    }
}

struct CloudFolderWatch: Codable, Identifiable {
    struct Stamp: Equatable, Codable {
        let folder: Bool
        let size: Int64?
        let modified: Date?
        let etag: String?

        func sameMetadata(as other: Self) -> Bool {
            func tag(_ raw: String) -> String { raw.hasPrefix("W/") ? String(raw.dropFirst(2)) : raw }
            if folder != other.folder { return false }
            if let size, let candidate = other.size, size != candidate { return false }
            if let modified, let candidate = other.modified, modified != candidate { return false }
            if let etag, let candidate = other.etag, tag(etag) != tag(candidate) { return false }
            return true
        }
    }
    struct Change: Codable, Identifiable {
        let id: UUID
        let url: URL
        let kind: String
        let date: Date
    }
    let id: UUID
    let url: URL
    var snapshot: [URL: Stamp]?
    var checked: Date?
    var error: String?
    var changes: [Change] = []

    mutating func accept(_ entries: [DAVEntry], at now: Date) {
        var next: [URL: Stamp] = [:]
        for entry in entries {
            next[entry.url] = Stamp(folder: entry.isDirectory, size: entry.size, modified: entry.modifiedAt, etag: entry.etag)
        }
        if let old = snapshot {
            var additions: [Change] = []
            for (url, stamp) in next where old[url]?.sameMetadata(as: stamp) != true {
                additions.append(.init(id: UUID(), url: url, kind: old[url] == nil ? "新增" : "修改", date: now))
            }
            for url in old.keys where next[url] == nil {
                additions.append(.init(id: UUID(), url: url, kind: "移出", date: now))
            }
            changes = Array((additions.sorted { $0.url.path < $1.url.path } + changes).prefix(100))
        }
        snapshot = next
        checked = now
        error = nil
    }
}

@MainActor
final class FolderTools: ObservableObject {
    let cloud: CloudModel
    @Published var mode = 0
    @Published private(set) var scan = CloudFolderScan()
    @Published private(set) var scanning = false
    @Published private(set) var scanURL: URL?
    @Published private(set) var message = ""
    @Published private(set) var polling = false
    @Published private var records: [String: [CloudFolderWatch]] = [:]
    var watches: [CloudFolderWatch] { cloud.savedConnectionID.flatMap { records[$0] } ?? [] }
    var changes: [CloudFolderWatch.Change] { watches.flatMap(\.changes).sorted { $0.date > $1.date } }
    private let store: URL
    private var scanTask: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var generation = UUID()
    private var observedAccount: String?
    private var binding: AnyCancellable?
    init(_ cloud: CloudModel) {
        self.cloud = cloud
        store = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("KCloud+/folder-watches.json")
        if let data = try? Data(contentsOf: store),
           let decoded = try? JSONDecoder().decode([String: [CloudFolderWatch]].self, from: data) { records = decoded }
        observedAccount = cloud.savedConnectionID
        binding = cloud.objectWillChange.debounce(for: .milliseconds(40), scheduler: RunLoop.main).sink { [weak self] in
            guard let self, observedAccount != cloud.savedConnectionID else { return }
            observedAccount = cloud.savedConnectionID
            generation = UUID(); scanTask?.cancel(); scanURL = nil; scanning = false
            scan = CloudFolderScan(); message = ""
        }
    }

    func start() {
        guard timer == nil else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                do { try await Task.sleep(for: .seconds(300)) } catch { return }
            }
        }
    }
    func stop() { timer?.cancel(); timer = nil; cancelScan() }
    func cancelScan() { scanTask?.cancel() }
    func showError(_ error: Error) { message = error.localizedDescription }
    func addWatch(_ url: URL) async throws {
        let c = try cloud.accessCredentials()
        try DAVFiles.validateTarget(url, under: c.endpoint)
        mode = 0
        if !watches.contains(where: { $0.url == url }) {
            records[c.connectionID, default: []].append(.init(id: UUID(), url: url))
            save()
        }
        await refresh()
    }
    func removeWatch(_ id: UUID) {
        guard let account = cloud.savedConnectionID else { return }
        records[account]?.removeAll { $0.id == id }
        save()
    }
    private func save() {
        do {
            try FileManager.default.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(records).write(to: store, options: .atomic)
        } catch { showError(error) }
    }
    func refresh() async {
        guard !polling, !watches.isEmpty else { return }
        polling = true
        defer { polling = false }
        do {
            let c = try cloud.accessCredentials()
            for watch in watches {
                guard !Task.isCancelled, c.connectionID == cloud.savedConnectionID else { return }
                let result: [DAVEntry]
                do {
                    result = try await DAVFiles.list(endpoint: c.endpoint, username: c.username, password: c.password,
                                                     directory: watch.url, timeout: 25, requireComplete: true)
                } catch {
                    guard !Task.isCancelled, c.connectionID == cloud.savedConnectionID else { return }
                    if let i = watches.firstIndex(where: { $0.id == watch.id }) { records[c.connectionID]?[i].error = error.localizedDescription }
                    continue
                }
                guard !Task.isCancelled, c.connectionID == cloud.savedConnectionID else { return }
                if let i = watches.firstIndex(where: { $0.id == watch.id }) { records[c.connectionID]?[i].accept(result, at: Date()) }
            }
            save()
        } catch { showError(error) }
    }
    func count(_ url: URL) {
        mode = 1
        let token = UUID(); generation = token
        scanTask?.cancel()
        scanURL = url; scan = CloudFolderScan(); scanning = true; message = ""
        scanTask = Task {
            defer { if token == generation { scanning = false } }
            do {
                let c = try cloud.accessCredentials()
                try DAVFiles.validateTarget(url, under: c.endpoint)
                var lastUpdate = Date.distantPast
                let final = try await CloudFolderScan.walk(url) { folder in
                    try await DAVFiles.list(endpoint: c.endpoint, username: c.username, password: c.password,
                                            directory: folder, timeout: 30, requireComplete: true)
                } report: { partial in
                    if token == generation && Date().timeIntervalSince(lastUpdate) > 0.2 { self.scan = partial; lastUpdate = Date() }
                }
                guard c.connectionID == cloud.savedConnectionID, generation == token else { return }
                scan = final
                message = final.exceedsRange ? "部分统计 · 累计容量超过可显示范围" : final.unreadable + final.unknownSizes > 0 ? "部分统计 · 有目录或大小暂不可读" : "统计完成"
            } catch {
                guard generation == token else { return }
                message = Task.isCancelled ? "已停止 · 保留已统计的结果" : error.localizedDescription
            }
        }
    }
    func reveal(_ remote: URL) {
        guard let root = cloud.mountedPath, let endpoint = cloud.savedProfile?.endpoint else { return }
        do {
            try DAVFiles.validateTarget(remote, under: endpoint)
            let local = remote.pathComponents.dropFirst(endpoint.pathComponents.count)
                .reduce(URL(fileURLWithPath: root)) { $0.appendingPathComponent($1) }
            NSWorkspace.shared.activateFileViewerSelecting([local])
        } catch { showError(error) }
    }
}
