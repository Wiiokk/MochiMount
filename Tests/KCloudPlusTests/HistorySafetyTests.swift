import Foundation
import Testing
@testable import KCloudPlus

struct HistorySafetyTests {
    @Test func journalEncryptionIsRandomizedAndAuthenticated() throws {
        let sample = Data("folder-archive-contents-2026".utf8)
        let pass = "mock recovery 123"
        let box = try ProtectedJournalPackage.seal(sample, password: pass)
        let other = try ProtectedJournalPackage.seal(sample, password: pass)
        #expect(box != other)
        #expect(box.range(of: sample) == nil)
        #expect(try ProtectedJournalPackage.open(box, password: pass) == sample)
        #expect(throws: Error.self) { try ProtectedJournalPackage.open(box, password: "incorrect-password") }
        var damaged = box
        damaged[damaged.endIndex - 1] ^= 0x80
        #expect(throws: Error.self) { try ProtectedJournalPackage.open(damaged, password: pass) }
        #expect(throws: Error.self) { try ProtectedJournalPackage.seal(sample, password: "short") }
        #expect(throws: Error.self) { try ProtectedJournalPackage.open(box.prefix(8), password: pass) }
    }

    @Test func versionsDoNotShadowUndoAndOldRulesStayOptIn() throws {
        let past = Date(timeIntervalSinceNow: -60)
        let expiry = Date(timeIntervalSinceNow: 24 * 3600)
        let version = FinderTrashItem(id: UUID(), path: ["X", "Old"], directory: false, deleted: past,
                                      expires: expiry, ready: true, detail: nil, isVersion: true)
        let deletion = FinderTrashItem(id: UUID(), path: ["Z", "Other"], directory: false, deleted: past,
                                       expires: expiry, ready: true, detail: nil)
        let old = FinderTrashFolder(id: UUID(), item: "old", path: ["X"], enhancedVerification: true)
        let settings = FinderVersionPolicy(count: 5, days: 14, limitGiB: 10)
        let nested = FinderTrashFolder(id: UUID(), item: "sub", path: ["X", "Sub"], history: settings)
        let state = FinderTrashSnapshot(folders: [old, nested], items: [version, deletion])
        let reloaded = try JSONDecoder().decode(FinderTrashSnapshot.self, from: JSONEncoder().encode(state))
        #expect(reloaded.latest?.id == deletion.id)
        #expect(reloaded.versionRule(for: ["X", "Sub", "test"])?.history == settings)
        #expect(reloaded.versionRule(for: ["X", "Sub2", "test"]) == nil)
        #expect(reloaded.versionRule(for: ["X", "test"]) == nil)
        #expect(reloaded.requiresVerification(["X", "Sub", "test"]))
    }

    @Test func conservativePolicyDefaultsAndValidation() {
        #expect(FinderVersionPolicy().valid)
        #expect(!FinderVersionPolicy(count: 0).valid)
        #expect(!FinderVersionPolicy(days: -1).valid)
        #expect(!FinderVersionPolicy(limitGiB: Int.max).valid)
        let id = UUID()
        let state = FinderTrashSnapshot(folders: [
            FinderTrashFolder(id: id, item: "1", path: ["A"], history: FinderVersionPolicy()),
            FinderTrashFolder(id: UUID(), item: "2", path: ["A","B"], history: FinderVersionPolicy(days: 0))
        ], items: [])
        #expect(state.versionRule(for: ["A", "B", "file"])?.id == id)
        #expect(state.versionRule(for: ["A2", "B", "file"]) == nil)
    }
}

extension HistorySafetyTests {
    @Test func aStrengthenedDAVValidatorStillRequiresContentAndTimeEquality() {
        let hash = Data(repeating: 9, count: 32)
        let proof = UploadFingerprint(bytes: 4, sha256: hash)
        func entry(_ tag: String, _ timestamp: TimeInterval = 2) -> DAVEntry {
            DAVEntry(url: URL(string: "https://example.test/dav/file")!, name: "file", isDirectory: false,
                     size: 4, createdAt: nil, modifiedAt: Date(timeIntervalSince1970: timestamp), etag: tag)
        }
        let before = entry("W/\"a\"")
        let after = entry("\"a\"")
        #expect(ProviderDAVWrites.acceptsReadback(before, after: after, digest: hash, proof: proof))
        #expect(!ProviderDAVWrites.acceptsReadback(after, after: before, digest: hash, proof: proof))
        #expect(!ProviderDAVWrites.acceptsReadback(before, after: entry("\"b\""), digest: hash, proof: proof))
        #expect(!ProviderDAVWrites.acceptsReadback(before, after: entry("\"a\"", 3), digest: hash, proof: proof))
        #expect(!ProviderDAVWrites.acceptsReadback(before, after: after, digest: Data(repeating: 8, count: 32), proof: proof))
    }
}
