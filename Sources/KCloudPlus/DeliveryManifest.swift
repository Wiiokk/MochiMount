import CryptoKit
import Foundation

/// Only an explicit tray delivery knows the full expected set. Finder batches
/// contain observations, so they are never used as the expected side of this table.
struct DeliveryManifest: Identifiable, Codable, Sendable {
    enum Result: String, Codable, Sendable {
        case waiting, missing, wrongType, wrongSize, wrongContent, unknown, present, size, verified, skipped, stopped
        var label: String {
            switch self {
            case .waiting: tr("等待同步")
            case .missing: tr("云端未找到")
            case .wrongType: tr("名称或类型冲突")
            case .wrongSize: tr("大小不一致")
            case .wrongContent: tr("内容不一致")
            case .unknown: tr("暂时无法核实")
            case .present: tr("文件夹已找到")
            case .size: tr("大小一致")
            case .verified: tr("内容已验证")
            case .skipped: tr("已跳过")
            case .stopped: tr("未确认投递")
            }
        }
        var good: Bool { self == .size || self == .verified || self == .present }
        var needsReview: Bool { !good && self != .skipped }
    }
    struct Item: Identifiable, Codable, Sendable {
        var id = UUID()
        let parent: UUID
        let path: [String]
        let original: String
        let stamp: DropSourceStamp?
        let proof: UploadFingerprint?
        var result: Result
        // Keep content evidence separate from the most recent directory listing.
        // Optional fields preserve compatibility with saved v0.9 reports.
        var contentChecked: Date?
        var mismatch: Bool?
        var unconfirmed: Bool?
        var evidence: String {
            guard let date = contentChecked else { return "" }
            return (mismatch == true ? tr("上次内容不一致") : tr("上次内容一致")) + tr(" · ") +
                date.formatted(date: .abbreviated, time: .shortened)
        }
        var isFolder: Bool { stamp?.isDirectory == true }
        var name: String { path.joined(separator: "/") }
    }
    let id: UUID
    let account: String
    let target: [String]
    let created: Date
    var submitted: Date?
    var checked: Date?
    var items: [Item]
    var shouldRecheck: Bool {
        items.contains { [.waiting, .missing, .unknown, .stopped].contains($0.result) }
    }
    var fileCount: Int { items.filter { !$0.isFolder && $0.result != .skipped }.count }
    var missingProofCount: Int { items.filter { !$0.isFolder && $0.result != .skipped && $0.proof == nil }.count }
    var hasContentProof: Bool { items.contains { $0.proof != nil } }
    var title: String { items.first { $0.result != .skipped }?.path.first ?? tr("投递清单") }
    var pending: Int { items.filter { $0.result.needsReview }.count }
    var grouped: [Result: Int] { items.reduce(into: [:]) { $0[$1.result, default: 0] += 1 } }
    var totalBytes: Int64 {
        items.reduce(0) { total, item in
            guard !item.isFolder && item.result != .skipped else { return total }
            let sum = total.addingReportingOverflow(max(0, item.stamp?.bytes ?? 0))
            return sum.overflow ? .max : sum.partialValue
        }
    }

    /// Disk records are never authority to choose arbitrary paths. Each entry
    /// must have a complete chain of reviewed ancestors ending at its own root.
    func validate() throws {
        func safe(_ part: String) -> Bool {
            !part.isEmpty && part != "." && part != ".." && !part.contains("/") && !part.utf8.contains(0)
        }
        guard !account.isEmpty, !items.isEmpty, target.allSatisfy(safe), !BrowserSafety.possibleVault(target),
              Set(items.map(\.id)).count == items.count else { throw DAVFileError.invalidPath }
        var unique = Set<[String]>()
        var index = [UUID: [String: Item]]()
        for item in items where item.result != .skipped {
            let original = item.original.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard !item.path.isEmpty, item.path.allSatisfy(safe), !BrowserSafety.possibleVault(target + item.path),
                  unique.insert(item.path.map(UploadPreflight.nameKey)).inserted,
                  item.original.isEmpty ? item.path.count == 1 : (original.allSatisfy(safe) && original.count + 1 == item.path.count),
                  let stamp = item.stamp, stamp.isFile || stamp.isDirectory,
                  index[item.parent]?[item.original] == nil else { throw DAVFileError.invalidPath }
            index[item.parent, default: [:]][item.original] = item
        }
        for item in items where item.result != .skipped && !item.original.isEmpty {
            let parent = (item.original as NSString).deletingLastPathComponent
            guard let ancestor = index[item.parent]?[parent], ancestor.isFolder,
                  ancestor.path == Array(item.path.dropLast()) else { throw DAVFileError.invalidPath }
        }
    }

    static func prepare(_ plan: UploadPreflight, account: String, batch: UUID = UUID(), hashContents: Bool) async throws -> Self {
        let target = try DropDestinations.components(of: plan.destination, in: plan.domainRoot)
        guard !BrowserSafety.possibleVault(target) else { throw DAVFileError.invalidPath }
        var items: [Item] = []
        for row in plan.items {
            try Task.checkCancellation()
            guard row.canSelect && row.selected && row.update?.selected.isEmpty != true else {
                items.append(.init(parent: row.id, path: [row.outputName], original: "", stamp: nil, proof: nil, result: .skipped))
                continue
            }
            guard plan.nameProblem(for: row) == nil, !BrowserSafety.possibleVault(target + [row.outputName]) else {
                throw DAVFileError.invalidPath
            }
            // Include empty directories and implicit ancestors of selected update leaves.
            var selected: Set<String> = []
            for leaf in row.update?.selected ?? [] {
                var path = leaf.path
                while !path.isEmpty, selected.insert(path).inserted { path = (path as NSString).deletingLastPathComponent }
            }
            for path in row.stamps.keys.sorted() {
                try Task.checkCancellation()
                guard let stamp = row.stamps[path] else { continue }
                let output = [row.outputName] + row.mapped(path).split(separator: "/").map(String.init)
                let skip = (row.update != nil && !path.isEmpty && !selected.contains(path)) ||
                    (!path.isEmpty && output.last == ".DS_Store" && stamp.isFile) ||
                    (row.update == nil && row.excludedFiles.contains(path))
                let proof: UploadFingerprint? = hashContents && !skip && stamp.isFile
                    ? try row.readFile(path) { try ManagedUpload.fingerprint($0) } : nil
                items.append(.init(parent: row.id, path: output, original: path, stamp: stamp,
                                   proof: proof, result: skip ? .skipped : .stopped))
            }
        }
        let manifest = Self(id: batch, account: account, target: target, created: Date(), items: items)
        try manifest.validate()
        return manifest
    }

    mutating func markSubmitted(_ approved: Set<UUID>, now: Date = Date()) {
        for i in items.indices where approved.contains(items[i].parent) && items[i].result == .stopped { items[i].result = .waiting }
        submitted = now
    }

    mutating func acknowledge(_ result: FolderUpdate.Completion, parent: UUID, verified: Bool, at now: Date = Date()) {
        let path: String
        switch result {
        case .directory(let name): path = name
        case .file(let name, _, _): path = name
        }
        var ancestors = Set<String>([""])
        var stem = path
        while !stem.isEmpty {
            stem = (stem as NSString).deletingLastPathComponent
            ancestors.insert(stem)
        }
        for i in items.indices where items[i].parent == parent && items[i].result == .stopped {
            if ancestors.contains(items[i].original) { items[i].result = .waiting }
            else if items[i].original == path {
                items[i].result = .waiting
                if verified, case .file(_, _, let proof) = result, items[i].proof == proof {
                    items[i].contentChecked = now
                    items[i].mismatch = false
                }
            }
        }
        submitted = now
    }

    /// Read only the directories that contain expected items, one at a time.
    /// A failed or truncated listing is not evidence of absence. Never turn a
    /// recorded content mismatch into a green size-only result.
    func audit(credentials c: DAVAccessCredentials, deep: Bool, now: Date = Date(),
               authorize: @escaping @Sendable () async throws -> Void = {},
               progress: @escaping @Sendable (Int, Int) async -> Void = { _,_ in }) async throws -> Self {
        guard account == c.connectionID else { throw DAVFileError.invalidPath }
        try validate()
        let directory = try target.reduce(c.endpoint) { try DAVFiles.safeChildURL(endpoint: c.endpoint, directory: $0, name: $1) }
        return try await audit(deep: deep, now: now, list: { parent in
            try await authorize()
            let url = try parent.reduce(directory) { try DAVFiles.safeChildURL(endpoint: c.endpoint, directory: $0, name: $1) }
            return try await DAVFiles.list(endpoint: c.endpoint, username: c.username, password: c.password,
                                           directory: url, timeout: 30, requireComplete: true)
        }, verify: { file, proof in
            try await authorize()
            return try await ManagedUpload.matches(file, proof: proof, credentials: c)
        }, progress: progress)
    }

    func audit(deep: Bool, now: Date, list: ([String]) async throws -> [DAVEntry],
               verify: (DAVEntry, UploadFingerprint) async throws -> Bool,
               progress: (Int, Int) async -> Void = { _,_ in }) async throws -> Self {
        var next = self
        let indices = items.indices.filter { items[$0].result != .skipped }
        let groups = Dictionary(grouping: indices, by: { Array(items[$0].path.dropLast()) })
        let notFound: Result = now.timeIntervalSince(submitted ?? created) < 30 ? .waiting : .missing
        var parents = [[String]: Result]()
        var count = 0
        for path in groups.keys.sorted(by: { $0.count < $1.count }) {
            try Task.checkCancellation()
            var lookup: [String: [DAVEntry]] = [:]
            var failure: Result?
            if path.isEmpty || parents[path] == .present {
                do {
                    let entries = try await list(path)
                    lookup = Dictionary(grouping: entries) { UploadPreflight.nameKey($0.name) }
                } catch {
                    try Task.checkCancellation()
                    if error is CancellationError || ReconnectReason.recognizes(error) || ConnectionRecoveryPolicy.isTransient(error) { throw error }
                    failure = .unknown
                }
            } else {
                failure = parents[path] == .missing || parents[path] == .waiting ? notFound : .unknown
            }
            for index in groups[path] ?? [] {
                try Task.checkCancellation()
                let expected = items[index]
                guard let name = expected.path.last else { throw DAVFileError.invalidPath }
                let matches = lookup[UploadPreflight.nameKey(name)] ?? []
                let result: Result
                if let failure { result = failure }
                else if let entry = matches.first {
                    if matches.count != 1 || entry.name != name || entry.isDirectory != expected.isFolder { result = .wrongType }
                    else if expected.isFolder { result = .present }
                    else if entry.size == nil { result = .unknown }
                    else if entry.size != expected.stamp?.bytes { result = .wrongSize }
                    else if deep, let proof = expected.proof {
                        do { result = try await verify(entry, proof) ? .verified : .wrongContent }
                        catch {
                            try Task.checkCancellation()
                            if error is CancellationError || ReconnectReason.recognizes(error) || ConnectionRecoveryPolicy.isTransient(error) { throw error }
                            result = .unknown
                        }
                    } else { result = .size }
                } else { result = notFound }
                var row = expected
                if row.contentChecked == nil, expected.result == .wrongContent || expected.result == .verified {
                    row.contentChecked = checked
                    row.mismatch = expected.result == .wrongContent
                }
                if expected.result == .stopped { row.unconfirmed = true }
                if result == .verified || result == .wrongContent {
                    row.contentChecked = now
                    row.mismatch = result == .wrongContent
                    if result == .verified { row.unconfirmed = false }
                }
                // A confirmed missing item is repairable even if it previously contained
                // incorrect bytes. A size-only response cannot clear a mismatch.
                if result == .size && row.mismatch == true { row.result = .wrongContent }
                else if result == .size && row.unconfirmed == true { row.result = .stopped }
                else { row.result = result }
                next.items[index] = row
                if expected.isFolder { parents[expected.path] = result }
                count += 1
                if count.isMultiple(of: 32) || deep { await progress(count, indices.count) }
            }
            await progress(count, indices.count)
        }
        try Task.checkCancellation()
        next.checked = now
        return next
    }

    /// Exports evidence only, without the account, local absolute paths or security bookmarks.
    func exported() throws -> Data {
        struct Report: Encodable {
            struct Row: Encodable {
                let path: [String]
                let directory: Bool
                let bytes: Int64?
                let sha256: String?
                let status: String
                let contentChecked: Date?
                let contentMismatch: Bool?
            }
            let created: Date
            let checked: Date?
            let folder: [String]
            let items: [Row]
        }
        let rows = items.map { Report.Row(path: $0.path, directory: $0.isFolder, bytes: $0.isFolder ? nil : $0.stamp?.bytes,
                                          sha256: $0.proof?.hex, status: $0.result.label,
                                          contentChecked: $0.contentChecked, contentMismatch: $0.mismatch) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(Report(created: created, checked: checked, folder: target, items: rows))
    }
}

/// Per-account, atomic records contain relative names, file identities and optional
/// content digests. Source access must be explicitly granted again to fill gaps.
actor DeliveryArchive {
    static let shared = DeliveryArchive()
    let base: URL
    init(base: URL? = nil) {
        self.base = base ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("KCloud+/DeliveryChecks", isDirectory: true)
    }
    private func path(_ account: String) -> URL {
        base.appendingPathComponent(SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined(),
                                    isDirectory: true)
    }
    func save(_ report: DeliveryManifest) throws {
        try report.validate()
        let dir = path(report.account)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = dir.appendingPathComponent(report.id.uuidString + ".json")
        try JSONEncoder().encode(report).write(to: file, options: .atomic)
    }
    func load(_ account: String) throws -> [DeliveryManifest] {
        try history(account).reports
    }
    func history(_ account: String) throws -> (reports: [DeliveryManifest], damaged: Int) {
        let dir = path(account)
        guard FileManager.default.fileExists(atPath: dir.path) else { return ([], 0) }
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        var reports = [DeliveryManifest](), damaged = 0
        for file in files where file.pathExtension == "json" {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { continue }
            do { reports.append(try get(account: account, id: id)) }
            catch { damaged += 1 }
        }
        return (reports.sorted { $0.created > $1.created }, damaged)
    }
    func get(account: String, id: UUID) throws -> DeliveryManifest {
        let file = path(account).appendingPathComponent(id.uuidString + ".json")
        let report = try JSONDecoder().decode(DeliveryManifest.self, from: Data(contentsOf: file))
        guard report.id == id, report.account == account else { throw DAVFileError.invalidPath }
        try report.validate()
        return report
    }
    func remove(_ report: DeliveryManifest) throws {
        try FileManager.default.removeItem(at: path(report.account).appendingPathComponent(report.id.uuidString + ".json"))
    }
}

extension DeliveryManifest {
    /// Only publish the highest missing leaves/branches. Children outside a
    /// reviewed branch (including intentionally skipped updates) block repair.
    func missingBranches(parent: UUID) -> [Item] {
        let missing = items.filter { $0.parent == parent && $0.result == .missing }
        let keys = Set(missing.map(\.path))
        return missing.filter { !keys.contains(Array($0.path.dropLast())) }
    }

    func repairPlan(_ branch: Item, original: URL, destination: URL, root: URL, endpoint: URL) async throws -> UploadPreflight {
        let stale = CloudFailure(tr("原件或投递清单有变化，请重新投递并检查差异。"))
        try validate()
        guard branch.result == .missing, let leaf = branch.path.last, !BrowserSafety.possibleVault(target + branch.path),
              items.contains(where: { $0.id == branch.id && $0.parent == branch.parent && $0.original == branch.original &&
                                      $0.path == branch.path && $0.result == .missing }),
              let parentStamp = items.first(where: { $0.parent == branch.parent && $0.original.isEmpty })?.stamp,
              try DropSourceStamp(original) == parentStamp else { throw stale }
        let relative = branch.original.split(separator: "/").map(String.init)
        guard relative.allSatisfy({ $0 != "." && $0 != ".." && !$0.contains("\0") }) else { throw stale }
        var source = original
        var prefixPath = [String]()
        for component in relative {
            prefixPath.append(component)
            source.appendPathComponent(component)
            let stamp = try DropSourceStamp(source)
            let key = prefixPath.joined(separator: "/")
            guard stamp.isDirectory || stamp.isFile,
                  items.first(where: { $0.parent == branch.parent && $0.original == key })?.stamp == stamp else { throw stale }
        }
        let prefix = branch.path.dropLast()
        guard try DropDestinations.components(of: destination, in: root) == target + prefix else { throw stale }
        var plan = try await UploadPreflight.inspect(sources: [source], destination: destination, root: root, endpoint: endpoint)
        plan.repairNames()
        guard var row = plan.items.first, row.canSelect else { throw stale }
        row.name = leaf
        let expected = items.filter { $0.parent == branch.parent && $0.path.starts(with: branch.path) }
        guard expected.count == row.stamps.count else { throw stale }
        for expectedItem in expected {
            try Task.checkCancellation()
            let originalPath = expectedItem.original.split(separator: "/").map(String.init)
            let local = originalPath.dropFirst(relative.count).joined(separator: "/")
            guard expectedItem.result == .missing, originalPath.starts(with: relative),
                  let current = row.stamps[local], current == expectedItem.stamp,
                  expectedItem.path == branch.path + row.mapped(local).split(separator: "/").map(String.init) else { throw stale }
            if let proof = expectedItem.proof, try row.readFile(local, { try ManagedUpload.fingerprint($0) }) != proof { throw stale }
        }
        plan.items[0] = row
        guard plan.nameProblem(for: row) == nil else {
            throw CloudFailure(tr("访达已有同名项目，可能仍在同步。未重复投递。"))
        }
        return plan
    }
}
