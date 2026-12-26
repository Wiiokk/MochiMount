import Darwin
import CryptoKit
import Foundation

/// Payload blocks allocated to each class. APFS clones and snapshots may share those blocks.
struct CacheDiskUsage: Codable, Equatable, Sendable {
    var heldBytes: Int64 = 0
    var reclaimableBytes: Int64 = 0
    var protectedBytes: Int64 = 0
    var availableBytes: Int64?
    var isPartial = false
    var protection: [String: Int64]?
    var catalog: [CacheResident]?
    var policy: FinderCachePolicy?
    var omittedCount: Int?
    var protectedGroups: [(reason: String, bytes: Int64)] {
        var groups = protection ?? [:]
        var rest = max(0, protectedBytes)
        for value in groups.values {
            guard value >= 0, value <= rest else { return [(tr("尚未确定副本状态"), max(0, protectedBytes))] }
            rest -= value
        }
        if rest > 0 { groups[tr("尚未确定副本状态"), default: 0] += rest }
        return groups.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    private var measuredBytes: Int64? {
        guard heldBytes >= 0, protectedBytes >= 0, reclaimableBytes >= 0,
              heldBytes <= Int64.max - protectedBytes,
              reclaimableBytes <= Int64.max - protectedBytes - heldBytes else { return nil }
        return heldBytes + reclaimableBytes + protectedBytes
    }

    var totalBytes: Int64 { measuredBytes ?? 0 }

    /// Finder and the app return independent measurements. A failed scan is not a zero.
    static func combined(app: Self?, finder: Self?, finderEnabled: Bool) -> Self? {
        var sum = Self()
        var measured = false
        for sample in finderEnabled ? [app, finder] : [app] {
            guard let sample, let bytes = sample.measuredBytes, bytes <= Int64.max - sum.totalBytes else {
                sum.isPartial = true
                continue
            }
            measured = true
            sum.isPartial = sum.isPartial || sample.isPartial
            sum.heldBytes += sample.heldBytes
            sum.protectedBytes += sample.protectedBytes
            sum.reclaimableBytes += sample.reclaimableBytes
            for (reason, value) in sample.protectedGroups where value > 0 {
                if sum.protection == nil { sum.protection = [:] }
                sum.protection?[reason, default: 0] += value
            }
        }
        return measured ? sum : nil
    }
}

enum CacheDiskPressure {
    static let supportedGiB = [0, 2, 5, 10, 20]
    static func validated(_ value: Int?) -> Int { value.flatMap { supportedGiB.contains($0) ? $0 : nil } ?? 0 }
    static func bytes(_ value: Int) -> Int64 { Int64(validated(value)) * 1_073_741_824 }

    static func available(at url: URL) -> Int64? {
        var path = url.standardizedFileURL
        while true {
            var fs = statfs()
            if statfs(path.path, &fs) == 0 {
                let (capacity, overflow) = UInt64(fs.f_bavail).multipliedReportingOverflow(by: UInt64(fs.f_bsize))
                return overflow ? nil : Int64(clamping: capacity)
            }
            guard errno == ENOENT, path.path != "/" else { return nil }
            path.deleteLastPathComponent()
        }
    }
}

struct CacheAllocation {
    enum Kind: Int { case reclaimable, protected, held }
    private struct Inode: Hashable { let device: dev_t; let number: ino_t }
    private var files: [Inode: (Kind, Int64, String?)] = [:]
    var partial = false
    mutating func add(_ info: stat, as kind: Kind, reason: String? = nil) {
        guard (info.st_mode & S_IFMT) == S_IFREG else { return }
        let id = Inode(device: info.st_dev, number: info.st_ino)
        let bytes = max(0, Int64(info.st_blocks)) * 512
        var group = kind
        var category = reason
        if info.st_nlink > 1 && group == .reclaimable { group = .protected; category = tr("文件有多个硬链接") }
        if let previous = files[id], previous.0.rawValue > group.rawValue { group = previous.0 }
        files[id] = (group, bytes, category ?? files[id]?.2)
    }
    func usage(available: Int64?) -> CacheDiskUsage {
        var usage = CacheDiskUsage(availableBytes: available, isPartial: partial)
        for (kind, bytes, reason) in files.values {
            switch kind {
            case .held: usage.heldBytes += bytes
            case .protected:
                usage.protectedBytes += bytes
                if let reason, bytes > 0 {
                    if usage.protection == nil { usage.protection = [:] }
                    usage.protection?[reason, default: 0] += bytes
                }
            case .reclaimable: usage.reclaimableBytes += bytes
            }
        }
        return usage
    }
}


/// A row is only an observation. Release and hashing resolve the Finder ID again and
/// require both the same physical file and the same relative location.
struct CacheResident: Codable, Identifiable, Equatable, Sendable {
    enum State: String, Codable, Sendable { case held, protected, candidate }
    let id: String
    let path: [String]
    let parents: [String]
    let bytes: Int64
    let logical: Int64
    let accessed: Date
    let state: State
    let reason: String?
    let token: Data
    /// Present only for new inspector selections. Ordinary catalog entries and
    /// legacy rows still need an exact match of the original full token.
    var inspectorIdentity: Data?
    var name: String { path.last ?? tr("未命名") }
    var folder: String { path.dropLast().joined(separator: "/") }
    var selectable: Bool { state == .candidate && bytes > 0 }

    static func stamp(_ info: stat) -> Data {
        let fields = [String(info.st_dev), String(info.st_ino), String(info.st_size),
                      String(info.st_mtimespec.tv_sec), String(info.st_mtimespec.tv_nsec),
                      String(info.st_ctimespec.tv_sec), String(info.st_ctimespec.tv_nsec)]
        return Data(SHA256.hash(data: Data(fields.joined(separator: "|").utf8)))
    }

    static func identity(_ info: stat) -> Data {
        let fields = [String(info.st_dev), String(info.st_ino), String(info.st_size),
                      String(info.st_mtimespec.tv_sec), String(info.st_mtimespec.tv_nsec),
                      String(info.st_birthtimespec.tv_sec), String(info.st_birthtimespec.tv_nsec),
                      String(info.st_mode), String(info.st_uid), String(info.st_gid), String(info.st_flags)]
        return Data(SHA256.hash(data: Data(fields.joined(separator: "|").utf8)))
    }

    func sameInspectorFile(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_flags & UInt32(SF_DATALESS) == 0 &&
        info.st_nlink == 1 && info.st_size == logical && inspectorIdentity == Self.identity(info)
    }

    func matches(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_flags & UInt32(SF_DATALESS) == 0 &&
        info.st_nlink == 1 && info.st_size == logical && token == Self.stamp(info)
    }

    static func ranked(_ rows: [Self], idleDays: Int, now: Date = Date()) -> [Self] {
        let cutoff = now.addingTimeInterval(-Double(idleDays) * 86_400)
        return rows.filter { idleDays <= 0 || $0.accessed <= cutoff }.sorted {
            $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes
        }
    }

    static func potentialMatches(_ rows: [Self]) -> [Self] {
        let grouped = Dictionary(grouping: rows.filter { $0.logical > 0 && $0.state != .protected }, by: \.logical)
        return grouped.keys.sorted(by: >).flatMap { key in
            guard let batch = grouped[key], batch.count > 1 else { return [Self]() }
            return batch
        }
    }

    static func folders(_ rows: [Self], at level: [String]) -> [(name: String, items: [Self], bytes: Int64)] {
        let rows = rows.filter { $0.path.starts(with: level) && $0.path.count > level.count + 1 }
        let groups = Dictionary(grouping: rows, by: { $0.path[level.count] })
        return groups.map { (name: $0.key, items: $0.value, bytes: $0.value.reduce(0) { $0 + $1.bytes }) }
            .sorted { $0.bytes == $1.bytes ? $0.name < $1.name : $0.bytes > $1.bytes }
    }
}

/// Exclusions use persistent domain-specific folder IDs. Display paths are only hints.
struct FinderCachePolicy: Codable, Equatable, Sendable {
    static let limits = [0, 10, 20, 50, 100, 200, 500]
    var smart: SmartCacheRules?
    var limitGiB = 0
    var exclusions: [String: String] = [:]
    var budget: Int64? {
        guard limitGiB > 0, Self.limits.contains(limitGiB) else { return nil }
        return Int64(limitGiB) * 1_073_741_824
    }
    func excludes(_ chain: [String]) -> Bool { chain.contains { exclusions[$0] != nil } }
    var valid: Bool {
        smart?.valid != false && Self.limits.contains(limitGiB) && exclusions.count <= 256 &&
        exclusions.allSatisfy { UUID(uuidString: $0.key) != nil && !$0.value.isEmpty && $0.value.utf8.count <= 4096 }
    }
}

struct CacheToolRequest: Codable, Sendable {
    enum Action: String, Codable, Sendable { case limit, exclude, include, release, digest, fill, inspect, retain, unpin, smart }
    let action: Action
    var limit: Int?
    var folder: String?
    var row: CacheResident?
    var targets: [String]?
    var smart: SmartCacheRules?
    var expectedPath: [String]?
    /// Single-request IPC bookmark; never logged or saved on disk.
    var readBookmark: Data?
    var readsContents: Bool { action == .release || action == .digest || action == .fill || action == .retain }
}

struct CacheToolResult: Codable, Sendable {
    var policy: FinderCachePolicy?
    var digest: String?
    var accepted: Int?
    var skipped: Int?
    var released: Bool?
    var needsReadPermission: Bool?
    var inspector: CacheInspectorSnapshot?
}

/// A file can leave the pending set after a failed upload or a conflict. Keep both
/// the original and any conflict copy protected until their issue is reconciled.
enum CacheUploadGuard {
    private struct Activity: Decodable {
        let itemID: String?
        let conflictItemID: String?
        let direction: String?
        let state: String
        let resolvedBy: UUID?
        let issueKind: String?
    }

    static func protectedIDs(_ data: Data) throws -> Set<String> {
        let events = try JSONDecoder().decode([Activity].self, from: data)
        var result: Set<String> = []
        for event in events where event.direction != "download" && event.resolvedBy == nil {
            guard event.state != "succeeded" || event.issueKind != nil || event.conflictItemID != nil else { continue }
            if let item = event.itemID { result.insert(item) }
            if let copy = event.conflictItemID { result.insert(copy) }
        }
        return result
    }
}

/// Overrides are opt-in. Zero means inherit the global lifetime, never "evict now".
struct SmartCacheRules: Codable, Equatable, Sendable {
    static let intervals = [0, 6, 12, 24, 72, 168, 720]
    var movies = 6
    var archives = 12
    var documents = 168
    var extendFrequent = true
    var valid: Bool { [movies, archives, documents].allSatisfy(Self.intervals.contains) }

    func hours(name: String, fallback: Int, frequent: Bool) -> Int {
        let ext = (name as NSString).pathExtension.lowercased()
        let configured: Int
        switch ext {
        case "mov","mp4","mkv","avi","m4v","wmv","mpg","mpeg","webm","ts","flv": configured = movies
        case "zip","7z","rar","gz","tar","bz2","xz","tgz","dmg","iso": configured = archives
        case "ppt","pptx","doc","docx","xlsx","xls","pdf","key","numbers","pages","md","txt","rtf": configured = documents
        default: configured = 0
        }
        let regular = configured == 0 ? fallback : configured
        return extendFrequent && frequent ? max(regular, fallback, 168) : regular
    }
}

struct CacheInspectorSnapshot: Codable, Sendable {
    let path: [String]
    let directory: Bool
    let size: Int64?
    let modified: Date?
    let local: Bool?
    let allocated: Int64?
    let accessed: Date?
    let permanent: Bool
    let until: Date?
    let inherited: Bool
    let excluded: Bool
    let recentUses: Int
    let cachedRow: CacheResident?
    var smart: SmartCacheRules?
}
