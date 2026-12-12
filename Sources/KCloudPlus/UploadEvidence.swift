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

// The app and the provider each own their counters. Only the seven daily aggregates
// for the current domain cross the broker. No credentials, URLs or filenames.
struct TrafficDay: Codable, Equatable, Sendable, Identifiable {
    let date: Date
    var id: Date { date }
    var upload: Int64 = 0
    var download: Int64 = 0
    var verification: Int64 = 0
    var total: Int64 { upload + download + verification }
    mutating func add(_ other: Self) {
        func accumulate(_ a: Int64, _ b: Int64) -> Int64 {
            min(max(0, a), Int64.max / 4 - min(max(0, b), Int64.max / 4)) + min(max(0, b), Int64.max / 4)
        }
        upload = accumulate(upload, other.upload)
        download = accumulate(download, other.download)
        verification = accumulate(verification, other.verification)
    }
}

enum TrafficMeter {
    enum Kind { case upload, download, verification }
    static let lock = NSLock()
    static func week(_ rows: [TrafficDay], now: Date = Date(), calendar: Calendar = .current) -> [TrafficDay] {
        let start = calendar.startOfDay(for: now)
        return (-6...0).compactMap { offset -> TrafficDay? in
            guard let day = calendar.date(byAdding: .day, value: offset, to: start) else { return nil }
            var item = TrafficDay(date: day)
            for other in rows where calendar.isDate(day, inSameDayAs: other.date) { item.add(other) }
            return item
        }
    }
    static func read(_ account: String, defaults: UserDefaults = .standard) -> [TrafficDay] {
        let data = defaults.data(forKey: "MochiMount.Flow." + account) ?? Data()
        return week((try? JSONDecoder().decode([TrafficDay].self, from: data)) ?? [])
    }
    static func record(_ bytes: Int64, kind: Kind, account: String, defaults: UserDefaults = .standard) {
        guard bytes > 0, !account.isEmpty else { return }
        lock.withLock {
            var item = TrafficDay(date: Date())
            switch kind {
            case .upload: item.upload = bytes
            case .download: item.download = bytes
            case .verification: item.verification = bytes
            }
            if let encoded = try? JSONEncoder().encode(week(read(account, defaults: defaults) + [item])) {
                defaults.set(encoded, forKey: "MochiMount.Flow." + account)
            }
        }
    }
}

struct IndexHit: Codable, Identifiable, Equatable, Sendable {
    let parts: [String]
    let directory: Bool
    let size: Int64?
    let modified: Date?
    var finderID: String?
    var downloaded: Bool?
    var held: Bool?
    var pending: Bool?
    var fromListing: Bool?
    var etag: String?
    var id: String { parts.joined(separator: "/") }
    var name: String { parts.last ?? "" }
    var visible: Bool {
        !parts.isEmpty && !parts.contains { part in
            part.isEmpty || part == "." || part == ".." || part.contains("/") || part.contains("\0") ||
            part.hasPrefix("MochiMount-回收区-") || part.hasPrefix("MochiMount-Recovery-") || part.hasPrefix(".kcloud-")
        }
    }
}
struct LibrarySnapshot: Codable, Sendable {
    var rows: [IndexHit] = []
    var traffic: [TrafficDay] = []
    var pendingRecovery: Int?
    var truncated = false
}

// Token debt is per URLSession task, never a global lock on Finder callbacks.
// Small transfers can burst. Balancing resume calls never revive cancelled tasks.
final class TransferPacer: @unchecked Sendable {
    private let lock = NSLock()
    private var last: TimeInterval?
    private var lastBytes: Int64 = 0
    private var debt: Double = 0
    private var scheduled = false
    private let bytesPerSecond: Double
    init(upload: Bool, defaults: UserDefaults = .standard) {
        let mb = defaults.integer(forKey: upload ? "MochiMount.uploadMbps" : "MochiMount.downloadMbps")
        bytesPerSecond = Bundle.main.bundleIdentifier == "app.kcloudplus.desktop" ? Double(min(max(mb, 0), 100)) * 1_000_000 : 0
    }
    func observe(_ task: URLSessionTask, bytes: Int64) {
        guard bytesPerSecond > 0, bytes > 0 else { return }
        let delay: Double = lock.withLock {
            let now = ProcessInfo.processInfo.systemUptime
            debt = max(0, debt - (now - (last ?? now))) + Double(max(0, bytes - lastBytes)) / bytesPerSecond
            last = now
            lastBytes = bytes
            guard !scheduled, debt > 0.12, task.state == .running else { return 0 }
            scheduled = true
            return min(debt, 10)
        }
        guard delay > 0 else { return }
        task.suspend()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [self, weak task] in
            lock.withLock { scheduled = false }
            if let task, task.state == .suspended { task.resume() }
        }
    }
}
