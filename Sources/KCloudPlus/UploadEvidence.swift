import Foundation

/// The final WebDAV resource was present and reported the expected length after the commit.
struct UploadConfirmation: Codable, Equatable, Sendable {
    let name: String
    let bytes: Int64
    let confirmedAt: Date
    let etag: String?
    let modifiedAt: Date?
}

struct UploadFingerprint: Codable, Equatable, Sendable {
    let bytes: Int64
    let sha256: Data
}

/// Resolved by the active extension from a recorded pair of File Provider identifiers.
struct ConflictLocations: Codable, Equatable, Sendable {
    let original: URL?
    let copy: URL?
}

/// Written before PUT starts and again before the non-overwriting MOVE.
struct InterruptedUpload: Codable, Equatable, Sendable {
    let attempt: UUID
    let target: URL
    var fingerprint: UploadFingerprint? = nil
    var stagingETag: String? = nil
}

struct UploadCloudCheck: Codable, Equatable, Sendable {
    enum Result: String, Codable, Sendable { case matched, sizeOnly, changed, missing, unavailable }
    let result: Result
    let checkedAt: Date
    let name: String?
}

struct UploadCopyResult: Codable, Equatable, Sendable {
    static let limit = 50
    enum State: String, Codable, Sendable { case available, cloudOnly, retained, protected, unavailable, released }
    let id: UUID
    let state: State
    var bytes: Int64 = 0
    var message: String? = nil
}
