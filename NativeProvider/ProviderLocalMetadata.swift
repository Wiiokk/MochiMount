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
    var digest: Data {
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
    static func key(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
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
    }
    static let shared = ProviderActivity()
    private let notificationName: Notification.Name
    private let directory: (NSFileProviderDomain) throws -> URL
    private let lock = NSLock()
    private var domains: [String: [Row]] = [:]
    private var lastWrite: [String: TimeInterval] = [:]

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
        for i in rows.indices where rows[i].state == "running" {
            rows[i].state = "failed"
            rows[i].message = "扩展重新启动，请在访达核对同步结果。" + rows[i].message
        }
        domains[key] = rows
        return rows
    }
    func snapshot(_ domain: NSFileProviderDomain) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        return try JSONEncoder().encode(load(domain).filter { $0.recoveryOnly != true || $0.state == "failed" })
    }
    func record(domain: NSFileProviderDomain, id: UUID, name: String, direction: ProviderTransferDirection = .upload,
                done: Int64? = nil, total: Int64? = nil,
                state: String = "running", message: String? = nil, recoveryOnly: Bool = false) {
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
        row.state = state
        if let message {
            row.message = recoveryOnly && state == "failed" && !row.message.isEmpty ? message + "\n" + row.message : message
        }
        if recoveryOnly && (state == "succeeded" || state == "cancelled") {
            guard let i else { return }
            rows.remove(at: i)
        } else if let i { rows[i] = row } else { rows.insert(row, at: 0) }
        let active = rows.filter { $0.state == "running" }.count
        if rows.count > active + 60, let expired = rows.lastIndex(where: { $0.state != "running" }) { rows.remove(at: expired) }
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
    private var started = false
    private var finished = false
    private var warning = ""

    init(_ domain: NSFileProviderDomain, _ name: String, direction: ProviderTransferDirection,
         progress: Progress = Progress(totalUnitCount: 1), activity: ProviderActivity = .shared, reportsFailure: Bool = true) {
        self.domain = domain
        self.name = name
        self.direction = direction
        self.progress = progress
        self.activity = activity
        self.reportsFailure = reportsFailure
    }

    func checkpoint(_ note: String) {
        lock.withLock {
            guard started, !finished else { return }
            activity.record(domain: domain, id: row, name: name, direction: direction, message: note)
        }
    }

    func setWarning(_ value: String) { lock.withLock { warning = value } }

    func update(_ bytes: Int64, _ total: Int64?) {
        lock.withLock {
            guard !finished else { return }
            started = true
            progress.totalUnitCount = total.map { max(1, $0) } ?? -1
            progress.completedUnitCount = max(progress.completedUnitCount, bytes)
            activity.record(domain: domain, id: row, name: name, direction: direction, done: bytes, total: total)
        }
    }

    func finish(_ error: Error? = nil) {
        lock.withLock {
            guard !finished else { return }
            finished = true
            if error == nil {
                if progress.totalUnitCount < 1 { progress.totalUnitCount = max(1, progress.completedUnitCount) }
                progress.completedUnitCount = progress.totalUnitCount
            }
            // A Finder rename, tag change, or replay without a body transfers no bytes.
            guard started || (reportsFailure && error != nil) else { return }
            let cancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
            let state = error == nil ? "succeeded" : (cancelled ? "cancelled" : "failed")
            let message = cancelled ? "已取消。" : (error?.localizedDescription ?? warning)
            activity.record(domain: domain, id: row, name: name, direction: direction, state: state, message: message)
        }
    }
}
