import Foundation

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
