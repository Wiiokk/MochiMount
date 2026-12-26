import FileProvider
import Foundation
import UniformTypeIdentifiers

// Synthetic pending sets only. No provider registration, real domain I/O or network.
private final class Fixture: NSObject, NSFileProviderItem {
    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let contentType: UTType
    let isUploading: Bool
    let isDownloading: Bool
    let isUploaded = false // also true of the macOS downstream delete-if-empty scenario
    let uploadingError: Error?

    init(_ id: String, parent: NSFileProviderItemIdentifier = .init("parent"),
         type: UTType = .folder, uploading: Bool = false, downloading: Bool = false, failed: Bool = false) {
        itemIdentifier = .init(id)
        parentItemIdentifier = parent
        filename = "private-label-" + id
        contentType = type
        isUploading = uploading
        isDownloading = downloading
        uploadingError = failed ? URLError(.timedOut) : nil
    }
}

@main enum RepairStatusChecks {
    static func main() async throws {
        let empty = PendingMembership([])
        let a = Fixture("a"), b = Fixture("b")
        let pending = PendingMembership([a, b])
        precondition(empty.membershipStamp == nil)
        precondition(pending.membershipStamp?.utf8.count == 32)
        precondition(pending.membershipStamp == PendingMembership([b, a]).membershipStamp)
        precondition(pending.membershipStamp != PendingMembership([a, Fixture("c")]).membershipStamp)
        precondition(PendingMembership([Fixture("ab"), Fixture("c")]).membershipStamp !=
                     PendingMembership([Fixture("a"), Fixture("bc")]).membershipStamp)
        var report = PendingReview(inactive: [], pending: 2, uploading: 0, uploadErrors: 0, checkedAt: Date())
        let old = try JSONDecoder().decode(PendingReview.self, from: JSONEncoder().encode(report))
        precondition(old.valid(for: []) && old.membershipStamp == nil && old.repair == nil)
        report.repair = .init(kind: .insufficientEvidence, count: 1, checkedAt: Date())
        report.membershipStamp = pending.membershipStamp
        let encoded = try JSONEncoder().encode(report)
        let decoded = try JSONDecoder().decode(PendingReview.self, from: encoded)
        precondition(decoded == report && decoded.valid(for: []))
        precondition(!String(decoding: encoded, as: UTF8.self).contains("private-label"))
        report.membershipStamp = "unexpected"
        precondition(!report.valid(for: []))
        report.membershipStamp = pending.membershipStamp
        report.repair = .init(kind: .checking, count: -1, checkedAt: Date())
        precondition(!report.valid(for: []))

        let domain = NSFileProviderDomain(identifier: .init(UUID().uuidString), displayName: "Test")
        let worker = DirectoryReconciliation(domain) { folders in
            // Missing creation dates from macOS must not prevent consulting
            // the index, and must never be manufactured from the current time.
            precondition(folders.allSatisfy { $0.created == nil })
            let ids = Set(folders.map(\.id))
            if ids.contains("changed") { throw DAVFileError.stale }
            if ids.contains("offline") { throw URLError(.notConnectedToInternet) }
            let kind: DirectoryRepairStatus.Kind = ids.contains("a") ? .insufficientEvidence : .restored
            return .init(kind: kind, count: ids.count, checkedAt: Date())
        }
        func wait(_ rows: [Fixture], for expected: DirectoryRepairStatus.Kind) async throws {
            for _ in 0..<100 {
                if worker.review(rows)?.kind == expected { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            fatalError("Missing repair state \(expected)")
        }
        precondition(worker.review([]) == nil)
        precondition(worker.review([a,b])?.kind == .checking)
        try await wait([b,a], for: .insufficientEvidence)
        let status = worker.review([a,b])
        precondition(status?.count == 2 && status == worker.review([b,a]))
        let replacement = [b, Fixture("c")]
        precondition(worker.review(replacement)?.kind == .checking)
        try await wait(replacement, for: .restored)
        precondition(worker.review([])?.kind == .restored)
        precondition(worker.review([]) == nil)
        try await wait([Fixture("changed")], for: .changed)
        try await wait([Fixture("offline")], for: .unavailable)
        for operation in [Fixture("upload", uploading: true), Fixture("download", downloading: true),
                          Fixture("failure", failed: true), Fixture("deleted", parent: .trashContainer),
                          Fixture("text", type: .plainText)] {
            precondition(worker.review([operation])?.kind == .busy)
        }
        precondition(worker.review(Array(repeating: a, count: 4097))?.kind == .oversized)
        precondition(worker.review([b])?.kind == .checking)
        worker.reset()
        try await Task.sleep(for: .milliseconds(20))
        precondition(worker.review([]) == nil)
        worker.invalidate()
        precondition(worker.review([a]) == nil)
        print("Pending fingerprints, queue-only reviews, restoration confirmation and repair isolation passed.")
    }
}
