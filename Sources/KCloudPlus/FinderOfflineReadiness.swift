import Foundation
import CryptoKit

struct FinderOfflineSnapshot: Codable, Sendable {
    var folders: [FinderOfflineFolder] = []
    var scanning = true
    var checkedAt: Date?
    var error: String?
    var localOnly: Bool?
}

struct FinderOfflineFolder: Codable, Identifiable, Sendable {
    struct Detail: Codable, Identifiable, Sendable {
        var id: String { (targetsParent ? "p" : "i") + target + "/" + path }
        let target: String
        let targetsParent: Bool
        let path: String
        let message: String
        let canRetry: Bool
        let isProblem: Bool
    }

    let id: String
    let name: String
    var keepUntil: Date?
    var singleFile: Bool?
    var manifestDate: Date?
    var localOnly: Bool?
    var inventoryWarning: String?
    var overflow: Bool?
    var finished = false
    var files = 0
    var ready = 0
    var knownBytes: Int64 = 0
    var readyBytes: Int64 = 0
    var unknownSizes = 0
    var unreadDirectories = 0
    var waitingDirectories = 0
    var problems = 0
    var detailCount = 0
    var details: [Detail] = []
    // The detail preview is truncated independently. Keep a bounded batch of
    // identities, never paths, for Finder to revalidate at request time.
    private(set) var pendingTargets: [String]?
    var retryTargets: [String] {
        guard finished else { return [] }
        var seen = Set<String>()
        let targets = pendingTargets ?? details.filter { $0.canRetry && !$0.targetsParent }.map(\.target)
        return targets.filter { seen.insert($0).inserted }
    }
    var readinessPercent: Int? {
        guard finished, unreadDirectories == 0 else { return nil }
        if isReady { return 100 }
        return files > 0 ? min(99, Int(100 * Double(ready) / Double(files))) : nil
    }

    var isReady: Bool {
        finished && ready == files && unreadDirectories == 0 && waitingDirectories == 0 && problems == 0
    }

    var bytesComplete: Bool { finished && unknownSizes == 0 && unreadDirectories == 0 }
    var remainingBytes: Int64 { knownBytes - readyBytes }

    mutating func file(bytes: Int64?, available: Bool) {
        files += 1
        if available { ready += 1 }
        guard let bytes, bytes >= 0 else { unknownSizes += 1; return }
        let sum = knownBytes.addingReportingOverflow(bytes)
        guard !sum.overflow else { unknownSizes += 1; return }
        knownBytes = sum.partialValue
        if available { readyBytes += bytes }
    }

    mutating func detail(id: String, targetsParent: Bool = false, path: String, message: String, retry: Bool, problem: Bool) {
        detailCount += 1
        if retry && !targetsParent {
            if (pendingTargets?.count ?? 0) < 8_192 {
                if pendingTargets == nil { pendingTargets = [] }
                pendingTargets?.append(id)
            } else { overflow = true }
        }
        if problem { problems += 1 }
        let detail = Detail(target: id, targetsParent: targetsParent, path: path, message: message, canRetry: retry, isProblem: problem)
        // Keep the IPC response bounded on large trees. Errors take precedence over queued downloads.
        if details.count < 32 { details.append(detail) }
        else if problem, let index = details.lastIndex(where: { !$0.isProblem }) { details[index] = detail }
    }
}


/// A read-only inventory. Do not store absolute URLs, credentials or signed links.
/// Never use it as permission to modify the cloud or remove a local file.
struct OfflineInventory: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        var id: String?
        var relative: String
        var directory: Bool
        var size: Int64?
    }
    let root: String
    let checkedAt: Date
    let items: [Entry]

    var valid: Bool {
        guard let first = items.first, first.id == root, first.relative.isEmpty,
              first.directory || items.count == 1 else { return false }
        var paths: Set<String> = []
        for entry in items {
            guard paths.insert(entry.relative).inserted, (entry.size ?? 0) >= 0 else { return false }
            if !entry.relative.isEmpty, entry.relative.split(separator: "/", omittingEmptySubsequences: false)
                .contains(where: { $0.isEmpty || $0 == ".." || $0 == "." }) { return false }
        }
        return true
    }

    struct Store {
        private let directory: URL
        private static func key(_ value: String) -> String {
            SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        init(account: String, base: URL? = nil) {
            let base = base ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            directory = base.appendingPathComponent("KCloud/Departure/" + Self.key(account), isDirectory: true)
        }
        private func url(_ root: String) -> URL { directory.appendingPathComponent(Self.key(root) + ".manifest") }
        func load(_ root: String) throws -> OfflineInventory {
            let data = try Data(contentsOf: url(root))
            let value = try PropertyListDecoder().decode(OfflineInventory.self, from: data)
            guard value.root == root, value.valid else { throw CocoaError(.fileReadCorruptFile) }
            return value
        }
        func save(_ value: OfflineInventory) throws {
            guard value.valid else { throw CocoaError(.fileWriteInvalidFileName) }
            let data = try PropertyListEncoder().encode(value)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: url(value.root), options: .atomic)
        }
        func purgeUnpinned(keeping roots: Set<String>) throws {
            let urls = Set(roots.map { url($0).lastPathComponent })
            for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                where file.pathExtension == "manifest" && !urls.contains(file.lastPathComponent) {
                try Task.checkCancellation()
                try? FileManager.default.removeItem(at: file)
            }
        }
    }
}

struct OfflineQueue: Sendable {
    struct Batch: Sendable {
        let folder: String
        let targets: [String]
    }
    let batches: [Batch]
    let count: Int
    let estimate: Int64
    let partial: Bool

    init(_ folders: [FinderOfflineFolder]) {
        var seen: Set<String> = []
        var groups: [Batch] = []
        var size: Int64 = 0
        var partial = false
        for folder in folders where folder.finished && !folder.isReady {
            let targets = folder.retryTargets.filter { seen.insert($0).inserted }
            for start in stride(from: 0, to: targets.count, by: 32) {
                groups.append(.init(folder: folder.id, targets: Array(targets[start..<min(start + 32, targets.count)])))
            }
            let sum = size.addingReportingOverflow(folder.remainingBytes)
            size = sum.overflow ? Int64.max : sum.partialValue
            partial = partial || sum.overflow || !folder.bytesComplete || folder.overflow == true
        }
        self.batches = groups
        self.count = seen.count
        self.estimate = size
        self.partial = partial
    }
}
