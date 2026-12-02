import Foundation

struct NativeBrokerRequest: Codable, Sendable {
    enum Operation: String, Codable, Sendable {
        case runtimeBuild
        case revealIssue, retryIssue, verifyUpload, inspectUploadCopies, releaseUploadCopies
        case conflictLocations
        case state, enable, configured, configure, disable, refresh, prune, diskUsage, activity, cancelDownload, open
    }
    let operation: Operation
    let account: String
    var endpoint: URL?
    var username: String?
    var password: String?
    var readOnly = false
    var maxAgeHours: Int?
    var reserveGiB: Int?
    var transferID: UUID?
    var revealConflict: Bool?
    var transferIDs: [UUID]?
}

struct NativeBrokerReply: Codable, Sendable {
    var runtimeBuild: MochiBuild?
    var root: URL?
    var flag = false
    var diskUsage: CacheDiskUsage?
    var activity: Data?
    var uploadCheck: UploadCloudCheck?
    var uploadCopies: [UploadCopyResult]?
    var conflictLocations: ConflictLocations?
    var error: String?
}
