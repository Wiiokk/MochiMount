import Darwin
import Foundation

/// Payload blocks allocated to each class. APFS clones and snapshots may share those blocks.
struct CacheDiskUsage: Codable, Equatable, Sendable {
    var heldBytes: Int64 = 0
    var reclaimableBytes: Int64 = 0
    var protectedBytes: Int64 = 0
    var availableBytes: Int64?
    var isPartial = false
    var totalBytes: Int64 { heldBytes + reclaimableBytes + protectedBytes }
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
    private var files: [Inode: (Kind, Int64)] = [:]
    var partial = false
    mutating func add(_ info: stat, as kind: Kind) {
        guard (info.st_mode & S_IFMT) == S_IFREG else { return }
        let id = Inode(device: info.st_dev, number: info.st_ino)
        let bytes = max(0, Int64(info.st_blocks)) * 512
        var group = kind
        if info.st_nlink > 1 && group == .reclaimable { group = .protected }
        if let previous = files[id], previous.0.rawValue > group.rawValue { group = previous.0 }
        files[id] = (group, bytes)
    }
    func usage(available: Int64?) -> CacheDiskUsage {
        var usage = CacheDiskUsage(availableBytes: available, isPartial: partial)
        for (kind, bytes) in files.values {
            switch kind {
            case .held: usage.heldBytes += bytes
            case .protected: usage.protectedBytes += bytes
            case .reclaimable: usage.reclaimableBytes += bytes
            }
        }
        return usage
    }
}
