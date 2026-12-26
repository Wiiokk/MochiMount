import Foundation
import Darwin

struct NativeBrokerRequest: Codable, Sendable {
    enum Operation: String, Codable, Sendable {
        case offlineLocal, cacheTool, offlineReadiness, revealOfflineItem, retryOfflineItem
        case pinSelection, applyDeadline
        case protectedTrash
        case librarySnapshot, runtimeBuild
        case revealIssue, retryIssue, verifyUpload, inspectUploadCopies, releaseUploadCopies
        case verificationTarget, conflictLocations
        case state, enable, configured, configure, disable, refresh, prune, diskUsage, activity, reviewPriorChanges, cancelDownload, open
    }
    let operation: Operation
    let account: String
    var trashRequest: FinderTrashRequest?
    var endpoint: URL?
    var username: String?
    var password: String?
    var readOnly = false
    var maxAgeHours: Int?
    var reserveGiB: Int?
    var transferID: UUID?
    var revealConflict: Bool?
    var transferIDs: [UUID]?
    var cacheTool: CacheToolRequest?
    var offlineFolder: String?
    var offlineItem: String?
    var refreshReadiness: Bool?
    var keepUntil: Date?

    // Both peers enforce this list. Do not route configuration, writes,
    // maintenance or commands that may repair a journal through a shared pipe.
    var canReuseStatusPipe: Bool {
        guard !account.isEmpty, username == nil, password == nil, endpoint == nil,
              cacheTool == nil, transferIDs == nil, transferID == nil,
              offlineFolder == nil, offlineItem == nil, keepUntil == nil,
              maxAgeHours == nil, reserveGiB == nil, !readOnly, revealConflict == nil,
              operation == .librarySnapshot || refreshReadiness == nil else { return false }
        switch operation {
        case .activity, .state, .librarySnapshot: return trashRequest == nil && refreshReadiness != true
        case .protectedTrash:
            guard let trashRequest, trashRequest.action == .checkHold else { return false }
            return trashRequest.id == nil && trashRequest.parent == nil && trashRequest.rename == nil &&
                trashRequest.history == nil && trashRequest.original == nil && trashRequest.parked == nil &&
                trashRequest.proof == nil && trashRequest.importedFolders == nil && trashRequest.journal == nil &&
                trashRequest.zeroReplacement == nil && trashRequest.allowOnce == nil
        default: return false
        }
    }
}

struct NativeBrokerReply: Codable, Sendable {
    var trashSnapshot: FinderTrashSnapshot?
    var librarySnapshot: LibrarySnapshot?
    var runtimeBuild: MochiBuild?
    var root: URL?
    var flag = false
    var cacheResult: CacheToolResult?
    var diskUsage: CacheDiskUsage?
    var activity: Data?
    var pendingReview: PendingReview?
    var verificationTarget: FinderVerificationTarget?
    var uploadCheck: UploadCloudCheck?
    var uploadCopies: [UploadCopyResult]?
    var conflictLocations: ConflictLocations?
    var pinSelection: FinderPinSelection?
    var offlineReadiness: FinderOfflineSnapshot?
    var error: String?
}

/// Separate from the EOF-delimited one-shot protocol. No credentials, cache of
/// responses, shared filesystem socket or process-independent listener.
struct BrokerStatusFrame<Payload: Codable>: Codable {
    let id: UUID
    let body: Payload
}

enum BrokerStatusIO {
    static let argument = "--status-pipe-v1"
    static let requestLimit = 16_384
    static let replyLimit = 8 * 1024 * 1024
    static let idleLimit: TimeInterval = 75

    static func supported(by info: [String: Any]?, hostBuild: String?) -> Bool {
        guard let hostBuild, !hostBuild.isEmpty, info?["MochiStatusPipeVersion"] as? Int == 1 else { return false }
        return info?["CFBundleVersion"] as? String == hostBuild
    }

    enum Failure: LocalizedError {
        case lost, timeout, malformed, busy
        var errorDescription: String? {
            switch self {
            case .lost: return tr("访达状态连接已中断。")
            case .timeout: return tr("访达状态查询超时。")
            case .malformed: return tr("访达状态响应不完整或不匹配。")
            case .busy: return tr("访达状态查询繁忙，请稍后再试。")
            }
        }
    }

    static func prepare(_ fd: Int32, writing: Bool) throws {
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0,
              !writing || fcntl(fd, F_SETNOSIGPIPE, 1) >= 0 else { throw Failure.lost }
    }

    // Strictly one outstanding frame. A single monotonic deadline covers the
    // complete frame, even when the peer trickles bytes or stops draining a pipe.
    private static func transfer(_ fd: Int32, buffer: UnsafeMutableRawBufferPointer, writing: Bool,
                                 until: TimeInterval, cancelled: (() -> Bool)?) throws {
        guard let base = buffer.baseAddress else { throw Failure.malformed }
        var at = 0
        while at < buffer.count {
            if cancelled?() == true { throw CancellationError() }
            let remaining = until - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw Failure.timeout }
            let milliseconds = min(cancelled == nil ? 90_000 : 150, ceil(remaining * 1_000))
            var entry = pollfd(fd: fd, events: Int16(writing ? POLLOUT : POLLIN), revents: 0)
            let rc = poll(&entry, 1, Int32(milliseconds))
            if rc == 0 || (rc < 0 && errno == EINTR) { continue }
            guard rc > 0, entry.revents & entry.events != 0 else { throw Failure.lost }
            let n = writing
                ? Darwin.write(fd, base.advanced(by: at), buffer.count - at)
                : Darwin.read(fd, base.advanced(by: at), buffer.count - at)
            if n < 0 && (errno == EAGAIN || errno == EINTR) { continue }
            guard n > 0 else { throw Failure.lost }
            at += n
        }
    }

    static func send<T>(_ frame: BrokerStatusFrame<T>, to fd: Int32, limit: Int, until: TimeInterval,
                        cancelled: (() -> Bool)? = nil) throws {
        var bytes = try JSONEncoder().encode(frame)
        guard !bytes.isEmpty, bytes.count <= limit else { throw Failure.malformed }
        var length = UInt32(bytes.count).bigEndian
        try withUnsafeMutableBytes(of: &length) {
            try transfer(fd, buffer: $0, writing: true, until: until, cancelled: cancelled)
        }
        try bytes.withUnsafeMutableBytes {
            try transfer(fd, buffer: $0, writing: true, until: until, cancelled: cancelled)
        }
    }

    static func receive<T>(from fd: Int32, limit: Int, until: TimeInterval,
                           cancelled: (() -> Bool)? = nil) throws -> BrokerStatusFrame<T> {
        var length: UInt32 = 0
        try withUnsafeMutableBytes(of: &length) {
            try transfer(fd, buffer: $0, writing: false, until: until, cancelled: cancelled)
        }
        let count = Int(UInt32(bigEndian: length))
        guard count > 0, count <= limit else { throw Failure.malformed }
        var bytes = Data(count: count)
        try bytes.withUnsafeMutableBytes {
            try transfer(fd, buffer: $0, writing: false, until: until, cancelled: cancelled)
        }
        return try JSONDecoder().decode(BrokerStatusFrame<T>.self, from: bytes)
    }
}
