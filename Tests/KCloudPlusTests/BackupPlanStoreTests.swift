import Foundation
import Testing
@testable import KCloudPlus

struct BackupPlanStoreTests {
    private func withStore(_ body: (BackupPlanStore, BackupRule) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = BackupPlanStore(directory: directory)
        #expect(try store.load().rules.isEmpty)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var rule = BackupRule(id: UUID(), account: "one", sourceName: "docs", bookmark: Data([1, 4]), target: ["Projects"],
                              identity: try .init(directory), schedule: .hourly)
        rule.latest = BackupReceipt(uploaded: 3)
        try body(store, rule)
    }

    @Test func oldPlansGainASecondCopyWithoutChangingSchedule() throws {
        try withStore { store, rule in
            let encoded = try JSONEncoder().encode([rule])
            try encoded.write(to: store.primary)
            #expect(try store.load().rules.first?.enabled == true)
            let mirror = try Data(contentsOf: store.mirror)
            try Data("corrupt".utf8).write(to: store.mirror)
            #expect(try store.load().rules.first?.enabled == true)
            #expect(try Data(contentsOf: store.primary) == encoded)
            #expect(try Data(contentsOf: store.mirror).count == mirror.count)
        }
    }

    @Test func truncatedPlanIsQuarantinedAndRestoredPausedAcrossRestarts() throws {
        try withStore { store, rule in
            try store.save([rule])
            let broken = Data("[{".utf8)
            try broken.write(to: store.primary)
            let result = try store.load()
            #expect(!result.notice.isEmpty)
            let restored = try #require(result.rules.first)
            #expect(restored.id == rule.id && restored.identity == rule.identity)
            #expect(restored.bookmark == rule.bookmark && restored.target == rule.target)
            #expect(restored.latest?.id == rule.latest?.id)
            #expect(!restored.enabled)
            #expect(restored.failure == BackupPlanStore.review)
            let reopened = try #require(try store.load().rules.first)
            #expect(!reopened.due(now: Date.distantFuture, mounted: true))
            let files = try FileManager.default.contentsOfDirectory(at: store.directory, includingPropertiesForKeys: nil)
            #expect(files.count == 3)
            let original = try #require(files.first { $0.lastPathComponent.hasPrefix("plans.json.damaged-") })
            #expect(try Data(contentsOf: original) == broken)
            for file in files {
                let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
                #expect(attrs[.posixPermissions] as? Int == 0o600)
            }
        }
    }

    @Test func missingPrimaryRecoversOnlyPlansStillAuthorized() throws {
        try withStore { store, rule in
            let removed = BackupRule(id: UUID(), account: "two", sourceName: "tmp", bookmark: Data([9]), target: [])
            try store.save([rule, removed])
            try store.save([rule])
            try FileManager.default.removeItem(at: store.primary)
            let recovered = try store.load()
            #expect(recovered.rules.map(\.id) == [rule.id])
            #expect(recovered.rules.first?.enabled == false)
            try store.save([])
            try FileManager.default.removeItem(at: store.primary)
            #expect(try store.load().rules.isEmpty)
        }
    }

    @Test func interruptedRevocationNeverBringsBackTheRemovedPlan() throws {
        try withStore { store, rule in
            let removed = BackupRule(id: UUID(), account: "one", sourceName: "old", bookmark: Data([3]), target: [])
            try store.save([rule, removed])
            let oldPrimary = try Data(contentsOf: store.primary)
            let oldMirror = try Data(contentsOf: store.mirror)
            try store.save([rule])
            // Simulate power loss after either one of the two files has changed.
            for (file, stale) in [(store.primary, oldPrimary), (store.mirror, oldMirror)] {
                try stale.write(to: file)
                let restored = try store.load()
                #expect(restored.rules.map(\.id) == [rule.id])
                #expect(restored.rules.first?.enabled == false)
                #expect(!restored.notice.isEmpty)
                #expect(try store.load().rules.map(\.id) == [rule.id])
            }
        }
    }

    @Test func digestMismatchAndCorruptPrimaryBlockRecoveryWithoutOverwritingEither() throws {
        try withStore { store, rule in
            try store.save([rule])
            var snapshot = try JSONDecoder().decode([String: Data].self, from: Data(contentsOf: store.mirror))
            snapshot["payload"] = Data("[]".utf8)
            let altered = try JSONEncoder().encode(snapshot)
            let broken = Data("[".utf8)
            try altered.write(to: store.mirror)
            try broken.write(to: store.primary)
            #expect(throws: (any Error).self) { try store.load() }
            #expect(try Data(contentsOf: store.primary) == broken)
            #expect(try Data(contentsOf: store.mirror) == altered)
        }
    }

    @Test func invalidOrUnwritableSnapshotDoesNotCommitChanges() throws {
        try withStore { store, rule in
            try store.save([rule])
            let old = try Data(contentsOf: store.primary)
            #expect(throws: (any Error).self) { try store.save([rule, rule]) }
            var invalid = rule
            invalid.hour = 24
            #expect(throws: (any Error).self) { try store.save([invalid]) }
            try FileManager.default.removeItem(at: store.mirror)
            try FileManager.default.createDirectory(at: store.mirror, withIntermediateDirectories: false)
            #expect(throws: (any Error).self) { try store.load() }
            #expect(throws: (any Error).self) { try store.save([]) }
            #expect(try Data(contentsOf: store.primary) == old)
        }
    }
}
