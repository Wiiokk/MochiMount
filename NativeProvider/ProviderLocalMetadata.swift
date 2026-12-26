import CryptoKit
import FileProvider
import Foundation

/// Finder-specific attributes belong to this Mac and follow the domain's persistent item ID.
struct ProviderLocalMetadata: Codable {
    var tagData: Data?
    var extendedAttributes: [String: Data] = [:]
    var creationDate: Date?
    var contentModificationDate: Date?
    var lastUsedDate: Date?
    private var flags: UInt?
    private var typeCode: UInt32?
    private var creatorCode: UInt32?
    var fileSystemFlags: NSFileProviderFileSystemFlags? { flags.map(NSFileProviderFileSystemFlags.init(rawValue:)) }
    var typeAndCreator: NSFileProviderTypeAndCreator? {
        guard let typeCode, let creatorCode else { return nil }
        return NSFileProviderTypeAndCreator(type: typeCode, creator: creatorCode)
    }
    private static let emptyDigest = ProviderLocalMetadata().encodedDigest
    var digest: Data {
        if tagData == nil && extendedAttributes.isEmpty && creationDate == nil &&
            contentModificationDate == nil && lastUsedDate == nil && flags == nil &&
            typeCode == nil && creatorCode == nil { return Self.emptyDigest }
        return encodedDigest
    }
    private var encodedDigest: Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return Data(SHA256.hash(data: (try? encoder.encode(self)) ?? Data()))
    }

    private static let lock = NSLock()
    private static func file(_ domain: NSFileProviderDomain, _ id: NSFileProviderItemIdentifier) throws -> URL {
        try ProviderStorage.directory(domain).appendingPathComponent("item-" + ProviderStorage.key(id.rawValue) + ".json")
    }
    static func storedFiles(in domain: NSFileProviderDomain) throws -> Set<String> {
        let files = try FileManager.default.contentsOfDirectory(atPath: ProviderStorage.directory(domain).path)
        return Set(files.filter { $0.hasPrefix("item-") && $0.hasSuffix(".json") })
    }
    static func cached(in domain: NSFileProviderDomain, id: NSFileProviderItemIdentifier, files: Set<String>) throws -> Self {
        guard !files.isEmpty, files.contains("item-" + ProviderStorage.key(id.rawValue) + ".json") else { return Self() }
        return try read(domain: domain, identifier: id)
    }
    static func read(domain: NSFileProviderDomain, identifier: NSFileProviderItemIdentifier) throws -> Self {
        do { return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file(domain, identifier))) }
        catch let failure as CocoaError where failure.code == .fileReadNoSuchFile { return Self() }
    }
    static func update(_ item: NSFileProviderItem, fields: NSFileProviderItemFields,
                       domain: NSFileProviderDomain, identifier: NSFileProviderItemIdentifier) throws {
        lock.lock()
        defer { lock.unlock() }
        var value = try read(domain: domain, identifier: identifier)
        let previous = value.digest
        if fields.contains(.tagData) { value.tagData = item.tagData ?? nil }
        if fields.contains(.extendedAttributes) { value.extendedAttributes = item.extendedAttributes ?? [:] }
        if fields.contains(.creationDate) { value.creationDate = item.creationDate ?? nil }
        if fields.contains(.contentModificationDate) { value.contentModificationDate = item.contentModificationDate ?? nil }
        if fields.contains(.lastUsedDate) { value.lastUsedDate = item.lastUsedDate ?? nil }
        if fields.contains(.fileSystemFlags) { value.flags = item.fileSystemFlags?.rawValue }
        if fields.contains(.typeAndCreator) {
            value.typeCode = item.typeAndCreator?.type
            value.creatorCode = item.typeAndCreator?.creator
        }
        guard value.digest != previous else { return }
        try JSONEncoder().encode(value).write(to: file(domain, identifier), options: .atomic)
    }
    static func remove(domain: NSFileProviderDomain, identifier: NSFileProviderItemIdentifier) throws {
        lock.lock()
        defer { lock.unlock() }
        do { try FileManager.default.removeItem(at: file(domain, identifier)) }
        catch let failure as CocoaError where failure.code == .fileNoSuchFile { }
    }
}

enum ProviderStorage {
    private static let hex = Array("0123456789abcdef".utf8)
    static func key(_ value: String) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(64)
        for byte in SHA256.hash(data: Data(value.utf8)) {
            bytes.append(hex[Int(byte >> 4)])
            bytes.append(hex[Int(byte & 15)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }
    static func directory(_ domain: NSFileProviderDomain) throws -> URL {
        let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                     appropriateFor: nil, create: true)
            .appendingPathComponent("KCloud+Provider/WriteState/" + key(domain.identifier.rawValue), isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return directory
    }
}

enum ProviderTransferDirection: String { case upload, download }

struct ProviderIssueContext {
    var itemID: String?
    var parentID: String?
    var conflictItemID: String?
    var conflictName: String?
    var operation: String?
    var sourceUploadID: String?
    var parentName: String?
}

struct ProviderUploadTarget {
    let item: NSFileProviderItemIdentifier
    let expectedBytes: Int64
    let started: Date
    let confirmation: UploadConfirmation?
}

/// Atomic snapshots let a relaunched extension continue reporting the last results to the host.
final class ProviderActivity: @unchecked Sendable {
    private struct Row: Codable {
        var id: UUID
        var name: String
        var done: Int64
        var total: Int64?
        var state: String
        var message: String
        var started: Double
        var direction: String?
        var recoveryOnly: Bool?
        var cancellable: Bool?
        var itemID: String?
        var parentID: String?
        var conflictItemID: String?
        var conflictName: String?
        var issueKind: String?
        var retryKind: String?
        var resolvedBy: UUID?
        var operation: String?
        var sourceUploadID: String?
        var parentName: String?
        var updated: Double?
        var uploadConfirmation: UploadConfirmation?
    }
    static let shared = ProviderActivity()
    private let notificationName: Notification.Name
    private let directory: (NSFileProviderDomain) throws -> URL
    private let lock = NSLock()
    private var domains: [String: [Row]] = [:] {
        didSet { snapshots.removeAll(keepingCapacity: true) }
    }
    private var snapshots: [String: Data] = [:]
    private var lastWrite: [String: TimeInterval] = [:]
    private var downloads: [String: [UUID: Progress]] = [:]

    init(notificationName: Notification.Name = .init("app.kcloudplus.desktop.upload-changed"),
         directory: @escaping (NSFileProviderDomain) throws -> URL = ProviderStorage.directory) {
        self.notificationName = notificationName
        self.directory = directory
    }

    private func load(_ domain: NSFileProviderDomain) throws -> [Row] {
        let key = domain.identifier.rawValue
        if let existing = domains[key] { return existing }
        let file = try directory(domain).appendingPathComponent("activity.json")
        var rows: [Row]
        do { rows = try JSONDecoder().decode([Row].self, from: Data(contentsOf: file)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { rows = [] }
        let interrupted = rows.indices.filter { rows[$0].state == "running" }
        for i in interrupted {
            rows[i].state = "failed"
            rows[i].cancellable = false
            rows[i].issueKind = rows[i].conflictItemID == nil ? "interrupted" : "conflictCopy"
            rows[i].retryKind = rows[i].direction == "download" && rows[i].itemID != nil ? "download" : nil
            rows[i].message = tr("扩展重新启动，请在访达核对同步结果。") + rows[i].message
        }
        // Preserve the resolution before routine successful transfers roll off
        // the 60-entry history. Older releases only resolved these in the UI.
        var repaired = false
        let successes = rows.filter { $0.operation == "createFolder" && $0.state == "succeeded" }
        for success in successes {
            if Self.resolveRetries(of: success, in: &rows) { repaired = true }
        }
        if !interrupted.isEmpty || repaired { try JSONEncoder().encode(rows).write(to: file, options: .atomic) }
        domains[key] = rows
        return rows
    }
    func hasRunningWork(_ domain: NSFileProviderDomain) -> Bool {
        lock.withLock {
            let key = domain.identifier.rawValue
            // Only live jobs count. A recovered log is not a running task.
            return downloads[key]?.isEmpty == false || domains[key]?.contains { $0.state == "running" } == true
        }
    }

    /// Only this provider knows the identities of the original events. Do not
    /// hold the activity lock during index I/O, nor change the on-disk log.
    func inactiveNotes(_ domain: NSFileProviderDomain, ids: Set<UUID>,
                       excludes: (String?, String, String) throws -> Bool) throws -> Set<UUID> {
        let rows = try lock.withLock { try load(domain) }
        var inactive = Set<UUID>()
        for row in rows where ids.contains(row.id) {
            try Task.checkCancellation()
            guard row.state == "failed", row.done == 0, (row.total ?? 0) == 0,
                  row.uploadConfirmation == nil, row.sourceUploadID == nil, row.conflictItemID == nil,
                  row.retryKind == nil, row.resolvedBy == nil, row.recoveryOnly != true,
                  row.issueKind == nil || row.issueKind == "failed" || row.issueKind == "authorization",
                  let parent = row.parentID, !parent.isEmpty else { continue }
            if row.operation == "createFolder" {
                guard row.message.hasPrefix("目标文件夹中已有同名项目") else { continue }
            } else {
                guard row.itemID != nil, row.operation == "metadata" || row.operation == "rename" else { continue }
            }
            if (try? excludes(row.itemID, parent, row.name)) == true { inactive.insert(row.id) }
        }
        return inactive
    }

    func snapshot(_ domain: NSFileProviderDomain) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        let key = domain.identifier.rawValue
        if let cached = snapshots[key] { return cached }
        let rows = try load(domain)
        let data = try JSONEncoder().encode(rows.filter { $0.recoveryOnly != true || $0.state == "failed" })
        snapshots[key] = data
        return data
    }

    func conflictItems(_ domain: NSFileProviderDomain, id: UUID) throws -> (original: NSFileProviderItemIdentifier, copy: NSFileProviderItemIdentifier)? {
        try lock.withLock {
            guard let row = try load(domain).first(where: { $0.id == id }), row.direction == "upload",
                  row.issueKind == "conflictCopy", row.resolvedBy == nil,
                  let original = row.itemID, let copy = row.conflictItemID, original != copy else { return nil }
            let reserved: Set<String> = ["", NSFileProviderItemIdentifier.rootContainer.rawValue,
                                         NSFileProviderItemIdentifier.workingSet.rawValue, NSFileProviderItemIdentifier.trashContainer.rawValue]
            guard !reserved.contains(original), !reserved.contains(copy) else { return nil }
            return (.init(original), .init(copy))
        }
    }

    func uploadTargets(_ domain: NSFileProviderDomain, ids: [UUID]) throws -> [UUID: ProviderUploadTarget] {
        try lock.withLock {
            let requested = Set(ids)
            var found: [UUID: ProviderUploadTarget] = [:]
            for row in try load(domain) where requested.contains(row.id) && row.state == "succeeded" &&
                row.direction == "upload" && row.recoveryOnly != true {
                // v0.2 already verified the final length for these content operations.
                let isLegacyUpload = ["create", "modify", "move", "rename"].contains(row.operation ?? "") ||
                    row.conflictItemID != nil
                guard let item = row.conflictItemID ?? row.itemID,
                      let length = row.uploadConfirmation?.bytes ?? row.total, length >= 0,
                      row.uploadConfirmation != nil || (isLegacyUpload && row.done == length) else { continue }
                let identifier = NSFileProviderItemIdentifier(item)
                guard ![.rootContainer, .workingSet, .trashContainer].contains(identifier) else { continue }
                found[row.id] = ProviderUploadTarget(item: identifier, expectedBytes: length, started: Date(timeIntervalSince1970: row.started / 1000), confirmation: row.uploadConfirmation)
            }
            return found
        }
    }

    func setDownload(_ domain: NSFileProviderDomain, id: UUID, progress: Progress?) {
        lock.withLock {
            let key = domain.identifier.rawValue
            if let progress { downloads[key, default: [:]][id] = progress }
            else {
                downloads[key]?.removeValue(forKey: id)
                if downloads[key]?.isEmpty == true { downloads.removeValue(forKey: key) }
            }
        }
    }

    func cancelDownload(_ domain: NSFileProviderDomain, id: UUID) -> Bool {
        guard let progress = lock.withLock({ downloads[domain.identifier.rawValue]?[id] }) else { return false }
        progress.cancel()
        return true
    }

    /// Older extensions surfaced a refused delete as a transient error. File
    /// Provider can redeliver it days later, including after another guard is
    /// reviewed. Identify that old request by stable ID, never by filename.
    func hasRejectedDeletion(_ domain: NSFileProviderDomain, item: String,
                             ancestors: () throws -> [String]) throws -> Bool {
        let blocked = try lock.withLock {
            Set(try load(domain).compactMap { row -> String? in
                guard row.operation == "delete", row.recoveryOnly == true, row.state == "failed",
                      row.resolvedBy == nil, let key = row.itemID, !key.isEmpty,
                      row.issueKind == "deletionRefused" ||
                      row.message == MochiLanguage.refused
                else { return nil }
                return key
            })
        }
        if blocked.isEmpty { return false }
        if blocked.contains(item) { return true }
        return try !blocked.isDisjoint(with: ancestors())
    }

    /// A terminal rejection restored the server version. Earlier retries for
    /// this exact item no longer require a user action. Keep them in history.
    func rejectedDeletion(_ domain: NSFileProviderDomain, context: ProviderIssueContext) {
        guard let item = context.itemID else { return }
        lock.withLock {
            guard var rows = try? load(domain) else { return }
            var changed = false
            for i in rows.indices where rows[i].itemID == item && rows[i].operation == "delete"
                && rows[i].state == "failed" && rows[i].recoveryOnly == true {
                guard !rows[i].message.contains("MochiMount-Recovery-") else { continue }
                rows[i].state = "cancelled"
                rows[i].message = tr("已保留云端原件。")
                rows[i].issueKind = nil
                changed = true
            }
            guard changed, let data = try? JSONEncoder().encode(rows), let dir = try? directory(domain),
                  (try? data.write(to: dir.appendingPathComponent("activity.json"), options: .atomic)) != nil else { return }
            domains[domain.identifier.rawValue] = rows
            DistributedNotificationCenter.default().postNotificationName(notificationName, object: nil,
                                                                          userInfo: nil, deliverImmediately: true)
        }
    }

    @discardableResult
    private static func resolveRetries(of row: Row, in rows: inout [Row]) -> Bool {
        guard row.state == "succeeded", row.recoveryOnly != true, row.issueKind == nil,
              row.conflictItemID == nil, let item = row.itemID, !item.isEmpty else { return false }
        var changed = false
        for index in rows.indices {
            let previous = rows[index]
            guard previous.state == "failed", previous.resolvedBy == nil,
                  previous.direction == row.direction, previous.operation == row.operation,
                  previous.started <= row.started, previous.conflictItemID == nil,
                  previous.issueKind != "warning", previous.issueKind != "conflictCopy",
                  previous.recoveryOnly != true else { continue }
            let retriedContents = previous.retryKind != nil && previous.itemID == item
            let sameRequest = previous.sourceUploadID != nil && previous.sourceUploadID == row.sourceUploadID
            // A folder creation carries no payload. For legacy rows only, the
            // same confirmed folder in the same parent satisfies that request.
            let legacyFolder = row.operation == "createFolder" && previous.sourceUploadID == nil && previous.itemID == nil
            let retriedCreate = (sameRequest || legacyFolder) && previous.parentID != nil
                && previous.parentID == row.parentID && previous.name == row.name
            guard retriedContents || retriedCreate else { continue }
            rows[index].resolvedBy = row.id
            rows[index].retryKind = nil
            changed = true
        }
        return changed
    }

    func record(domain: NSFileProviderDomain, id: UUID, name: String, direction: ProviderTransferDirection = .upload,
                done: Int64? = nil, total: Int64? = nil,
                state: String = "running", message: String? = nil, recoveryOnly: Bool = false,
                context: ProviderIssueContext = .init(), issueKind: String? = nil, retryKind: String? = nil,
                uploadConfirmation: UploadConfirmation? = nil) {
        lock.lock()
        defer { lock.unlock() }
        let key = domain.identifier.rawValue
        guard var rows = try? load(domain) else { return }
        let i = rows.firstIndex { $0.id == id }
        var row = i.map { rows[$0] } ?? Row(id: id, name: name, done: 0, total: total, state: state,
                                           message: "", started: Date().timeIntervalSince1970 * 1000,
                                           direction: direction.rawValue, recoveryOnly: recoveryOnly ? true : nil)
        if i != nil, row.state != "running" { return }
        if let done { row.done = max(row.done, done) }
        if let total { row.total = total }
        row.itemID = context.itemID ?? row.itemID
        row.parentID = context.parentID ?? row.parentID
        row.conflictItemID = context.conflictItemID ?? row.conflictItemID
        row.conflictName = context.conflictName ?? row.conflictName
        row.operation = context.operation ?? row.operation ?? (direction == .download ? "download" : nil)
        row.sourceUploadID = context.sourceUploadID ?? row.sourceUploadID
        row.parentName = context.parentName ?? row.parentName
        if row.state != state || i == nil { row.updated = Date().timeIntervalSince1970 * 1000 }
        row.uploadConfirmation = uploadConfirmation ?? row.uploadConfirmation
        row.issueKind = issueKind ?? (state == "failed" ? "failed" : row.issueKind)
        row.retryKind = state == "failed" && row.itemID != nil ? retryKind : nil
        row.state = state
        row.cancellable = state == "running" && downloads[key]?[id] != nil
        if let message = message.map(MochiLanguage.journalMessage) {
            // A recovery checkpoint identifies the parked original. Keep it alongside the actual failure.
            row.message = state == "failed" && !row.message.isEmpty && row.message != message ? message + "\n" + row.message : message
        }
        if recoveryOnly && (state == "succeeded" || state == "cancelled") {
            guard let i else { return }
            rows.remove(at: i)
        } else if let i { rows[i] = row } else { rows.insert(row, at: 0) }
        if state == "succeeded", !recoveryOnly { Self.resolveRetries(of: row, in: &rows) }
        if state != "running" {
            // A busy transfer queue must not immediately push unresolved failures out of the issue center.
            var issues = 0, transfers = 0, uploads = 0
            rows.removeAll { row in
                if row.state == "running" { return false }
                if row.issueKind != nil || row.state == "failed" {
                    issues += 1
                    return issues > 200
                }
                if row.uploadConfirmation != nil {
                    uploads += 1
                    return uploads > 400
                }
                transfers += 1
                return transfers > 60
            }
        }
        domains[key] = rows
        let now = ProcessInfo.processInfo.systemUptime
        if i == nil || message != nil || state != "running" || now - (lastWrite[key] ?? 0) >= 0.5 {
            guard let data = try? JSONEncoder().encode(rows), let root = try? directory(domain) else { return }
            if (try? data.write(to: root.appendingPathComponent("activity.json"), options: .atomic)) != nil {
                lastWrite[key] = now
                DistributedNotificationCenter.default().postNotificationName(notificationName,
                    object: nil, userInfo: nil, deliverImmediately: true)
            }
        }
    }
}

/// One row for each content operation, from its first byte count through final verification.
final class ProviderTransferProgress: @unchecked Sendable {
    let progress: Progress
    private let row = UUID()
    private let domain: NSFileProviderDomain
    private let name: String
    private let direction: ProviderTransferDirection
    private let activity: ProviderActivity
    private let reportsFailure: Bool
    private let lock = NSLock()
    private var proof: UploadFingerprint?
    func recordProof(_ fingerprint: UploadFingerprint) { lock.withLock { proof = fingerprint } }

    private var started = false
    private var finished = false
    private var warning = ""
    private var context: ProviderIssueContext
    private var hasRecoveryCheckpoint = false

    init(_ domain: NSFileProviderDomain, _ name: String, direction: ProviderTransferDirection,
         progress: Progress = Progress(totalUnitCount: 1), activity: ProviderActivity = .shared,
         reportsFailure: Bool = true, context: ProviderIssueContext = .init()) {
        self.domain = domain
        self.name = name
        self.direction = direction
        self.progress = progress
        self.activity = activity
        self.reportsFailure = reportsFailure
        self.context = context
    }

    func checkpoint(_ note: String) {
        lock.withLock {
            guard !finished else { return }
            hasRecoveryCheckpoint = true
            activity.record(domain: domain, id: row, name: name, direction: direction, message: note, context: context)
        }
    }

    func setWarning(_ value: String) { lock.withLock { warning = value } }

    func setDestinationName(_ value: String) { lock.withLock { context.parentName = value } }

    func identify(_ item: NSFileProviderItem) {
        lock.withLock {
            context.itemID = item.itemIdentifier.rawValue
            context.parentID = item.parentItemIdentifier.rawValue
        }
    }

    func savedConflict(_ copy: NSFileProviderItem) {
        lock.withLock {
            context.conflictItemID = copy.itemIdentifier.rawValue
            context.conflictName = copy.filename
            warning = tr("云端原件自上次同步后已有修改。本机更改已保存为“") + copy.filename + tr("”。")
            activity.record(domain: domain, id: row, name: name, direction: direction, message: warning,
                            context: context, issueKind: "conflictCopy")
        }
    }

    func update(_ bytes: Int64, _ total: Int64?) {
        lock.withLock {
            guard !finished else { return }
            if !started, direction == .download { activity.setDownload(domain, id: row, progress: progress) }
            started = true
            progress.totalUnitCount = total.map { max(1, $0) } ?? -1
            progress.completedUnitCount = max(progress.completedUnitCount, bytes)
            activity.record(domain: domain, id: row, name: name, direction: direction, done: bytes, total: total, context: context)
        }
    }

    func finish(_ error: Error? = nil, retryKind: String? = nil, confirmedUpload: UploadConfirmation? = nil,
                sourceRemoved: Bool = false) {
        lock.withLock {
            guard !finished else { return }
            finished = true
            if direction == .download { activity.setDownload(domain, id: row, progress: nil) }
            if error == nil {
                if progress.totalUnitCount < 1 { progress.totalUnitCount = max(1, progress.completedUnitCount) }
                progress.completedUnitCount = progress.totalUnitCount
            }
            // Folder receipts connect the children of one Finder import. Other
            // metadata-only changes stay out of the transfer history.
            guard started || context.operation == "createFolder" || confirmedUpload != nil ||
                    context.conflictItemID != nil || (reportsFailure && error != nil) else { return }
            let cancelled = sourceRemoved || error is CancellationError || (error as? URLError)?.code == .cancelled
            let state = error == nil ? "succeeded" : (cancelled ? "cancelled" : "failed")
            let cause = error.map { error -> String in
                let ns = error as NSError
                guard ns.domain == NSFileProviderErrorDomain else { return MochiLanguage.journalMessage(error.localizedDescription) }
                switch ns.code {
                case NSFileProviderError.versionNoLongerAvailable.rawValue: return tr("传输期间云端文件版本已变化，请重新下载当前版本。")
                case NSFileProviderError.noSuchItem.rawValue: return tr("找不到这个云端项目，它可能已被移走或删除。")
                case NSFileProviderError.notAuthenticated.rawValue: return "访达授权已失效，请在连接设置中重新验证。"
                case NSFileProviderError.filenameCollision.rawValue: return "目标文件夹中已有同名项目，请先在访达核对文件名。"
                default: return MochiLanguage.journalMessage(error.localizedDescription)
                }
            }
            let message = sourceRemoved ? tr("源文件已移走或移除，本次上传已停止。") : (cancelled ? tr("已取消。") : (cause ?? warning))
            let auth = error.map { error -> Bool in
                let ns = error as NSError
                if ns.domain == NSFileProviderErrorDomain, ns.code == NSFileProviderError.notAuthenticated.rawValue { return true }
                switch error { case DAVProbeError.invalidCredentials, DAVProbeError.http(401): return true; default: return false }
            } ?? false
            let kind = context.conflictItemID != nil ? "conflictCopy" : (auth ? "authorization" : (error == nil && !warning.isEmpty ? "warning" : nil))
            var receipt = confirmedUpload
            receipt?.fingerprint = proof
            activity.record(domain: domain, id: row, name: name, direction: direction, done: confirmedUpload?.bytes,
                            total: confirmedUpload?.bytes, state: state, message: message, context: context, issueKind: kind,
                            retryKind: context.conflictItemID == nil && !hasRecoveryCheckpoint ? retryKind : nil,
                            uploadConfirmation: receipt)
        }
    }
}
