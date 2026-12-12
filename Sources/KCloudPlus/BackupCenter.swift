import AppKit
import Combine
import IOKit.ps
import UniformTypeIdentifiers

struct BackupRule: Codable, Identifiable {
    enum Rhythm: String, Codable, CaseIterable {
        case manual = "手动"
        case changes = "修改后检查"
        case hourly = "每小时"
        case daily = "每天"
        case attached = "接入磁盘时"
    }
    let id: UUID
    let account: String
    let sourceName: String
    var bookmark: Data
    let target: [String]
    var identity: SourceID?
    var schedule: Rhythm = .manual
    var hour = 22
    static let defaultExclusions = ".env, .env.*, .ssh, .gnupg, .aws, .netrc, *.pem, *.p12"
    var exclude = Self.defaultExclusions
    var unmetered = true
    var powered = false
    var enabled = true
    var latest: BackupReceipt?
    var lastAttempt: Date?
    var failure: String?
    var archive: String { BackupEngine.archiveName(sourceName, id: id) }
    var location: String { (["123云盘"] + target + [archive]).joined(separator: " › ") }
    var frequency: String { schedule == .daily ? String(format: "每日 %02d:00", hour) : schedule.rawValue }

    /// A security bookmark may resolve by path after a disk has been swapped.
    /// The authorized directory itself must still be the one the user picked.
    struct SourceID: Codable, Equatable {
        let volume: String?
        let inode: ino_t
        init(_ source: URL) throws {
            let stamp = try DropSourceStamp(source)
            guard stamp.isDirectory else { throw DAVFileError.invalidPath }
            volume = try source.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
            inode = stamp.inode
        }
    }
    func verifyIdentity(_ source: URL) throws {
        if let identity, try identity != SourceID(source) {
            throw CloudFailure("原件目录或所在磁盘已更换。为保护隐私，请为新目录建立独立的备份计划。")
        }
    }

    func due(now: Date, mounted: Bool, calendar: Calendar = .current) -> Bool {
        guard schedule != .manual, enabled else { return false }
        if let lastAttempt, failure != nil && now.timeIntervalSince(lastAttempt) < 900 { return false }
        guard let last = latest?.finished else {
            return schedule != .daily || calendar.component(.hour, from: now) >= hour
        }
        switch schedule {
        case .manual: return false
        case .changes: return now.timeIntervalSince(last) >= 300
        case .hourly: return now.timeIntervalSince(last) >= 3600
        case .daily: return !calendar.isDate(now, inSameDayAs: last) && calendar.component(.hour, from: now) >= hour
        case .attached: return mounted || failure != nil
        }
    }
}

@MainActor final class BackupCenter: ObservableObject {
    static let shared = BackupCenter()
    @Published private(set) var rules = [BackupRule]()
    @Published private(set) var running: UUID?
    @Published private(set) var progress = ""
    @Published private(set) var storageIssue = ""
    @Published var notice = ""
    var busy: Bool { running != nil }
    func overview(for account: String?) -> (message: String, warning: Bool, active: Bool) {
        if !storageIssue.isEmpty { return ("无法读取计划", true, false) }
        let current = rules.filter { $0.account == account }
        if current.contains(where: { $0.id == running }) { return ("正在备份", false, true) }
        let failed = current.filter { $0.failure != nil }.count
        if failed > 0 { return ("\(failed) 项需检查", true, false) }
        if current.isEmpty { return ("尚未设置", false, false) }
        return ("已启用 \(current.filter(\.enabled).count) / \(current.count) 项", false, false)
    }
    private var task: Task<Void, Never>?
    private let directory: URL
    private var attached = Set<UUID>()
    private var quitting = false
    private var mounted: AnyCancellable?
    private var config: URL { directory.appendingPathComponent("plans.json") }
    private func journal(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString, isDirectory: true) }

    private init() {
        directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("KCloud+/BackupPlans", isDirectory: true)
        do {
            if FileManager.default.fileExists(atPath: config.path) {
                let loaded = try JSONDecoder().decode([BackupRule].self, from: Data(contentsOf: config))
                guard Set(loaded.map(\.id)).count == loaded.count,
                      loaded.allSatisfy({ !$0.account.isEmpty && !$0.bookmark.isEmpty && (0...23).contains($0.hour)
                        && $0.target.allSatisfy(DropDestinations.validComponent) && !BrowserSafety.possibleVault($0.target) })
                else { throw DAVFileError.invalidPath }
                rules = loaded
            }
        } catch { storageIssue = "备份计划无法读取，已保留原始记录并停止任务。请检查本机磁盘。" }
        mounted = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)
            .receive(on: RunLoop.main).sink { [weak self] note in
                guard let self, let volume = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
                for rule in self.rules where rule.schedule == .attached {
                    if let url = try? Self.resolve(rule), url.standardizedFileURL.pathComponents.starts(with: volume.standardizedFileURL.pathComponents) {
                        self.attached.remove(rule.id)
                    }
                }
            }
    }

    private static func resolve(_ rule: BackupRule) throws -> URL {
        var stale = false
        return try URL(resolvingBookmarkData: rule.bookmark, options: [.withSecurityScope, .withoutUI, .withoutMounting],
                       relativeTo: nil, bookmarkDataIsStale: &stale)
    }
    private static func isReady(_ source: URL) -> Bool {
        guard source.startAccessingSecurityScopedResource() else { return false }
        defer { source.stopAccessingSecurityScopedResource() }
        return (try? DropSourceStamp(source).isDirectory) == true
    }
    private static var onAC: Bool {
        guard let sources = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let kind = IOPSGetProvidingPowerSourceType(sources)?.takeUnretainedValue() else { return false }
        return (kind as String) == kIOPSACPowerValue
    }
    private func persist(_ next: [BackupRule]) throws {
        guard storageIssue.isEmpty else { throw CloudFailure(storageIssue) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(next).write(to: config, options: .atomic)
        rules = next
    }
    func update(_ rule: BackupRule, account: String?) throws {
        guard rule.account == account, !quitting, running != rule.id else { throw DAVFileError.stale }
        var next = rules
        if let i = next.firstIndex(where: { $0.id == rule.id }) {
            let old = next[i]
            guard old.account == account, old.target == rule.target, old.identity == nil || old.identity == rule.identity else {
                throw DAVFileError.stale
            }
            next[i] = rule
            next[i].latest = old.latest
            next[i].lastAttempt = old.lastAttempt
            next[i].failure = old.failure
            if old.schedule != rule.schedule { attached.remove(rule.id) }
        } else { next.append(rule) }
        try persist(next)
        notice = ""
    }
    func remove(_ rule: BackupRule, account: String?) {
        guard rule.account == account, running != rule.id else { return }
        do {
            try persist(rules.filter { $0.id != rule.id })
            let local = journal(rule.id)
            if FileManager.default.fileExists(atPath: local.path) { try FileManager.default.removeItem(at: local) }
            notice = "已移除本机计划，云端备份和原件均保留。"
        } catch { notice = error.localizedDescription }
    }
    func selectSource() throws -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.message = "仅选择需要备份的本机目录，应用会保存该目录的只读访问授权。"
        panel.prompt = "选择原件"
        return panel.runModal() == .OK ? panel.url : nil
    }
    func selectTarget(_ workspace: WorkspaceModel) throws -> [String]? {
        guard let root = workspace.deliveryRoot else { throw CloudFailure("请先启用访达位置。") }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.directoryURL = root
        panel.message = "请选择当前 123 云盘中的备份目标。每个计划会在这里创建独立文件夹。"
        panel.prompt = "选择目标"
        guard panel.runModal() == .OK, let folder = panel.url else { return nil }
        let path = try DropDestinations.components(of: folder, in: root)
        guard !BrowserSafety.possibleVault(path) else { throw DAVFileError.invalidPath }
        return path
    }
    func export(_ rule: BackupRule) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "备份索引.json"
        panel.message = "包含各文件最近一次备份路径和 SHA-256，未标注核验时间的文件仍需复核。请妥善保管。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let file = journal(rule.id)
        Task {
            do {
                let data = try await Task.detached { try BackupEngine.export(file) }.value
                try data.write(to: url, options: .atomic)
                notice = "已导出索引，包含先前备份且已从本机移走的文件。"
            } catch { notice = "无法导出索引。\(error.localizedDescription)" }
        }
    }
    func suspension(_ rule: BackupRule, workspace: WorkspaceModel) -> String? {
        let policy = NetworkPolicy.shared
        if workspace.deliveryRoot == nil { return "等待启用访达位置" }
        guard (try? workspace.dropEndpoint(account: rule.account)) != nil else { return "等待可写的云盘连接" }
        if !policy.online { return "等待网络" }
        if rule.unmetered && policy.expensive { return "等待非高成本网络" }
        if rule.powered && !Self.onAC { return "等待接通电源" }
        return nil
    }
    func tick(_ workspace: WorkspaceModel) {
        guard !quitting, !busy, storageIssue.isEmpty, !NetworkPolicy.shared.finishing, !NetworkPolicy.shared.deferBackground,
              let account = workspace.deliveryAccount else { return }
        let now = Date()
        for rule in rules where rule.account == account && rule.enabled && rule.schedule != .manual {
            guard suspension(rule, workspace: workspace) == nil else { continue }
            if rule.schedule == .attached {
                guard let src = try? Self.resolve(rule), Self.isReady(src) else {
                    attached.remove(rule.id)
                    continue
                }
            }
            if rule.due(now: now, mounted: !attached.contains(rule.id)) {
                run(rule, workspace: workspace, automated: true)
                return
            }
        }
    }
    func stop() { task?.cancel() }
    func cancelQuit() { quitting = false }
    func stopForQuit() async { quitting = true; stop(); await task?.value }

    private func authorize(_ rule: BackupRule, workspace: WorkspaceModel, automated: Bool, root: URL, endpoint: URL) throws {
        try Task.checkCancellation()
        if let message = suspension(rule, workspace: workspace) { throw CloudFailure(message) }
        guard !quitting, workspace.deliveryRoot == root, try workspace.dropEndpoint(account: rule.account) == endpoint,
              !automated || !NetworkPolicy.shared.deferBackground else { throw CancellationError() }
    }
    private nonisolated static func checkProtection(_ rule: BackupRule) async throws {
        try Task.checkCancellation()
        let protection = try await NativeProviderHost.protectedTrash(account: rule.account, .init(action: .rules))
        guard protection.safetyHold == nil else { throw CloudFailure("已暂停写入，请在「最近删除」中复核。") }
        if let reserved = protection.reservedDirectory, rule.target.first == reserved { throw DAVFileError.invalidPath }
    }

    func run(_ rule: BackupRule, workspace: WorkspaceModel, automated: Bool = false) {
        guard !quitting, !busy, storageIssue.isEmpty, rule.account == workspace.deliveryAccount,
              rules.contains(where: { $0.id == rule.id && $0.account == rule.account }) else { return }
        if let message = suspension(rule, workspace: workspace) { notice = message; return }
        guard let root = workspace.deliveryRoot else { return }
        running = rule.id
        progress = "正在读取备份计划…"
        notice = ""
        task = Task {
            defer { running = nil; progress = ""; task = nil }
            var updated = rule
            updated.lastAttempt = Date()
            let batch = UUID()
            do {
                let src = try Self.resolve(rule)
                guard src.startAccessingSecurityScopedResource() else { throw CloudFailure("请重新授权本机备份目录。") }
                defer { src.stopAccessingSecurityScopedResource() }
                guard BackupEngine.valid(source: src, provider: root) else { throw CloudFailure("请选择云盘位置以外的本机文件夹。") }
                try rule.verifyIdentity(src)
                try await workspace.validateDropDomain(account: rule.account, root: root)
                let c = try workspace.dropCredentials(account: rule.account)
                try await Self.checkProtection(rule)
                progress = "正在检查变更和排除项…"
                let receipt = try await BackupEngine.run(source: src, target: rule.target, archive: rule.archive,
                    exclusions: BackupEngine.Exclude.parsed(rule.exclude), journal: journal(rule.id), credentials: c,
                    sourceIdentity: rule.identity, authorize: { [self] in
                        try await self.authorize(rule, workspace: workspace, automated: automated, root: root, endpoint: c.endpoint)
                    }, beforeCommit: {
                        try await Self.checkProtection(rule)
                    }, announce: { [self] index, total, path in
                        await MainActor.run { progress = "\(index) / \(total) · " + path }
                    }, committed: { entry, proof in
                        try await workspace.recordFolderUpdate(entry, proof: proof, batch: batch, account: rule.account, verified: true)
                    })
                try Task.checkCancellation()
                updated.latest = receipt
                updated.failure = nil
                attached.insert(rule.id)
                if receipt.directories > 0 || receipt.uploaded > 0 {
                    try? await NativeProviderHost.refresh(account: rule.account)
                }
            } catch {
                updated.failure = error is CancellationError ? "已停止，已完成的备份会保留。" : error.localizedDescription
                if error is CancellationError && !quitting && Task.isCancelled { updated.enabled = false }
            }
            var next = rules
            if let i = next.firstIndex(where: { $0.id == rule.id }) {
                next[i] = updated
                do { try persist(next) }
                catch { storageIssue = "无法保存本次结果，已暂停自动备份。请检查磁盘空间后重新打开应用。" }
            }
        }
    }
}
