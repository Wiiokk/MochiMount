import Foundation
import Testing
@testable import KCloudPlus

struct FinderVerificationTests {
    @Test func ticketsCarryOnlyAOneTimeIdentifier() {
        let id = UUID()
        let link = FinderVerificationTarget.launchURL(ticket: id)
        #expect(FinderVerificationTarget.ticket(from: link) == id)
        for invalid in [link.absoluteString + "?data=x", link.absoluteString + "#x",
                        "https://verify/" + id.uuidString, "mochimount://else/" + id.uuidString] {
            #expect(FinderVerificationTarget.ticket(from: URL(string: invalid)!) == nil)
        }
    }

    @Test func durableProofsFollowRenamesWithoutMixingReusedPathsOrAccounts() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AppUploadBaselines(base: directory)
        let old = URL(string: "https://example.invalid/dav/old")!
        let new = URL(string: "https://example.invalid/dav/new")!
        func date(_ day: Double) -> Date { Date(timeIntervalSince1970: day * 86400) }
        let a = UploadFingerprint(bytes: 10, sha256: Data(repeating: 1, count: 32))
        let b = UploadFingerprint(bytes: 10, sha256: Data(repeating: 2, count: 32))
        try store.save(a, remote: old, account: "one", at: date(1))
        try store.save(b, remote: new, account: "one", at: date(2))
        try store.save(b, remote: old, account: "one", at: date(4))
        let moved = FinderVerificationTarget(remote: new, baseline: nil, previousPath: old, firstMovedAt: date(3), lastMovedAt: date(3))
        #expect(try AppUploadBaselines(base: directory).latest(for: moved, account: "one")?.fingerprint == a)
        #expect(try store.latest(for: moved, account: "two") == nil)
        let modified = FinderVerificationTarget(remote: new, baseline: UploadBaseline(fingerprint: b, uploadedAt: date(4)),
                                               previousPath: old, firstMovedAt: date(3), lastMovedAt: date(3))
        #expect(try store.latest(for: modified, account: "one")?.fingerprint == b)
    }
}
