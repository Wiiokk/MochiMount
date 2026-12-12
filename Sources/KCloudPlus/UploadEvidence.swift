import Foundation

/// The final WebDAV resource was present and reported the expected length after the commit.
struct UploadConfirmation: Codable, Equatable, Sendable {
    let name: String
    let bytes: Int64
    let confirmedAt: Date
    let etag: String?
    let modifiedAt: Date?
    var fingerprint: UploadFingerprint? = nil
    /// Set only after reading the published content back from the service.
    var contentVerifiedAt: Date? = nil
}

struct UploadFingerprint: Codable, Equatable, Sendable {
    var hex: String { sha256.map { String(format: "%02x", $0) }.joined() }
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
    enum Result: String, Codable, Sendable { case matched, sizeOnly, changed, missing, unavailable, contentMatched, contentMismatch }
    enum Failure: String, Codable, Sendable { case transient, authorization, location, incomplete, unknown }
    let result: Result
    let checkedAt: Date
    let name: String?
    var failure: Failure? = nil
}

struct UploadCopyResult: Codable, Equatable, Sendable {
    static let limit = 50
    enum State: String, Codable, Sendable { case available, cloudOnly, retained, protected, unavailable, released }
    let id: UUID
    let state: State
    var bytes: Int64 = 0
    var message: String? = nil
    var cloudCheck: UploadCloudCheck? = nil
}

struct UploadBaseline: Codable, Equatable, Sendable {
    let fingerprint: UploadFingerprint
    let uploadedAt: Date
}

/// A Finder action registers a one-time ticket with its own domain. Only the ticket travels in the launch URL.
struct FinderVerificationTarget: Codable, Sendable {
    let remote: URL
    let baseline: UploadBaseline?
    let previousPath: URL?
    let firstMovedAt: Date?
    let lastMovedAt: Date?
    var purpose: String? = nil
    var itemID: String? = nil

    static func launchURL(ticket: UUID, purpose: String = "verify") -> URL {
        URL(string: "mochimount://" + purpose + "/" + ticket.uuidString)!
    }

    static func ticket(from url: URL, purpose: String = "verify") -> UUID? {
        guard url.scheme?.lowercased() == "mochimount", url.host == purpose,
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              url.pathComponents.count == 2 else { return nil }
        return UUID(uuidString: url.lastPathComponent)
    }
}

struct FinderPinSelection: Codable, Sendable {
    let count: Int
    let firstName: String
    let currentDeadline: Date?
}
