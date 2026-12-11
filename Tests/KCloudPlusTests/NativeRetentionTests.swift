import Darwin
import FileProvider
import Foundation
import Testing
@testable import KCloudPlus

struct NativeRetentionTests {
    @Test func finderPolicyAndLastAccessPersistPerDomain() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let epoch = Date(timeIntervalSince1970: 1_500_000_000)
        let file = NSFileProviderItemIdentifier("file")
        let store = NativeRetentionStore(account: "one", base: dir, clock: { epoch })
        let reopened = NativeRetentionStore(account: "one", base: dir, clock: { epoch.addingTimeInterval(90_000) })
        let nextDay = epoch.addingTimeInterval(24 * 3600 + 1)
        store.recordAccess(file)
        #expect(store.expired(before: epoch).isEmpty)
        #expect(store.expired(before: nextDay).map(\.identifier) == ["file"])
        try store.set(file, pinned: true)
        #expect(reopened.policy(for: file) == .downloadEagerlyAndKeepDownloaded)
        #expect(reopened.expired(before: nextDay).isEmpty)
        #expect(!NativeRetentionStore(account: "two", base: dir).isPinned(file))
        try reopened.set(file, pinned: false)
        #expect(reopened.policy(for: file) == .inherited)
        #expect(reopened.expired(before: nextDay).isEmpty)
        let stale = try #require(reopened.expired(before: epoch.addingTimeInterval(200_000)).first)
        try reopened.set(file, pinned: true)
        reopened.removeIfUnchanged(stale)
        #expect(reopened.isPinned(file))
    }

    @Test func timedPinExpiresRestoresAndHonorsRepinning() async throws {
        let f = try RetentionFixture()
        defer { f.clean() }
        let end = f.epoch.addingTimeInterval(3600)
        let later = NativeRetentionStore(account: "fixture", base: f.base, clock: { end })
        try f.store.setDeadline(f.parent, until: end, name: "folder", isDirectory: true)
        #expect(f.store.pinnedIdentifiers().contains(f.parent.rawValue))
        #expect(try f.store.readinessPins().map(\.identifier) == [f.parent.rawValue])
        #expect(f.store.policy(for: f.parent) == .downloadEagerlyAndKeepDownloaded)
        await #expect(throws: (any Error).self) {
            try await f.store.release(f.file, ancestors: { [$0, f.parent, .rootContainer] },
                                      evict: { _ in Issue.record("Inherited temporary pin was lost") }, download: { _ in })
        }
        #expect(later.policy(for: f.parent) == .inherited)
        var evicted = false
        try await later.release(f.file, ancestors: { [$0, f.parent, .rootContainer] }, evict: { _ in evicted = true }, download: { _ in })
        #expect(evicted)
        #expect(try later.readinessPins().isEmpty)
        let expired = try #require(later.expiredDeadlines().first)
        try later.setDeadline(f.parent, until: end.addingTimeInterval(3600), name: nil, isDirectory: nil)
        try later.acknowledgeExpiry(expired)
        #expect(later.isPinned(f.parent))
        try later.setDeadline(f.parent, until: nil, name: nil, isDirectory: nil)
        #expect(!later.isPinned(f.parent))
        try f.store.set(f.file, pinned: true)
        try f.store.setDeadline(f.file, until: end, name: nil, isDirectory: nil)
        #expect(later.isPinned(f.file))
        try later.acknowledgeExpiry(try #require(later.expiredDeadlines().first))
        #expect(later.isPinned(f.file))
        try f.store.setDeadline(f.parent, until: end, name: nil, isDirectory: nil)
        try f.store.set(f.parent, pinned: true)
        #expect(later.isPinned(f.parent) && later.pinSettings(f.parent).until == nil)
    }

    @Test func manualReleaseProtectsPinsAndPropagatesSystemRefusals() async throws {
        let f = try RetentionFixture()
        defer { f.clean() }
        let chain = [f.file, f.parent, .rootContainer]
        func release(_ evict: (NSFileProviderItemIdentifier) async throws -> Void,
                     download: (NSFileProviderItemIdentifier) async throws -> Void = { _ in }) async throws {
            try await f.store.release(f.file, ancestors: { _ in chain }, evict: evict, download: download)
        }
        f.store.recordAccess(f.file)
        try f.store.set(f.parent, pinned: true)
        var calls = 0
        await #expect(throws: (any Error).self) { try await release { _ in calls += 1 } }
        #expect(calls == 0)
        try f.store.set(f.parent, pinned: false)
        for refusal in [NSError(domain: NSPOSIXErrorDomain, code: Int(EBUSY)),
                        NSFileProviderError(.unsyncedEdits) as NSError,
                        NSFileProviderError(.nonEvictableChildren) as NSError] {
            do {
                try await release { _ in throw refusal }
                Issue.record("File Provider refusal was lost")
            } catch {
                let failure = error as NSError
                #expect(failure.code == refusal.code && failure.domain == refusal.domain)
                #expect(failure.userInfo[NSUnderlyingErrorKey] != nil)
            }
        }
        var restored = 0
        await #expect(throws: (any Error).self) {
            try await release({ _ in try f.store.set(f.parent, pinned: true) }, download: { _ in restored += 1 })
        }
        #expect(restored == 1)
        try f.store.set(f.parent, pinned: false)
        try await release { _ in calls += 1 }
        #expect(calls == 1)
        #expect(!f.store.expired(before: .distantFuture).contains { $0.identifier == f.file.rawValue })
    }

    @Test func idlePeriodUsesSavedHoursAndStrictBoundaries() async throws {
        let fixture = try RetentionFixture()
        defer { fixture.clean() }
        #expect(FinderCacheRetention.supportedHours == [24, 72, 168, 720])
        let legacy = Data(#"{"operation":"prune","account":"fixture","readOnly":false}"#.utf8)
        #expect(FinderCacheRetention.validated(try JSONDecoder().decode(NativeBrokerRequest.self, from: legacy).maxAgeHours) == 24)
        #expect(FinderCacheRetention.validated(-1) == 24)
        for hours in [24, 72, 168, 720] {
            let request = NativeBrokerRequest(operation: .prune, account: "fixture", maxAgeHours: hours)
            let decoded = try JSONDecoder().decode(NativeBrokerRequest.self, from: JSONEncoder().encode(request))
            let savedHours = try #require(decoded.maxAgeHours)
            fixture.store.recordAccess(fixture.file)
            if hours > 24 {
                #expect(await fixture.evictions(hours: savedHours, elapsed: 24 * 3600 + 1) == 0)
            }
            let limit = TimeInterval(hours * 3600)
            #expect(await fixture.evictions(hours: savedHours, elapsed: limit - 1) == 0)
            #expect(await fixture.evictions(hours: savedHours, elapsed: limit) == 0)
            #expect(await fixture.evictions(hours: savedHours, elapsed: limit + 1) == 1)
        }
    }

    @Test func fileReadsAndPinnedAncestorsProtectExpiredFiles() async throws {
        let f = try RetentionFixture()
        defer { f.clean() }
        f.store.recordAccess(f.file)
        try f.setFileReadTime(f.epoch.addingTimeInterval(2 * 3600))
        #expect(await f.evictions(hours: 24, elapsed: 26 * 3600) == 0)
        #expect(await f.evictions(hours: 24, elapsed: 26 * 3600 + 1) == 1)
        try f.setFileReadTime(f.epoch)
        try f.store.set(f.file, pinned: true)
        #expect(await f.evictions(hours: 720, elapsed: 800 * 3600) == 0)
        try f.store.set(f.file, pinned: false)
        try f.store.set(f.parent, pinned: true)
        #expect(await f.evictions(hours: 24, elapsed: 800 * 3600) == 0)
        try f.store.set(f.parent, pinned: false)
        #expect(await f.evictions(hours: 24, elapsed: 800 * 3600, onResolve: {
            try f.store.set(f.parent, pinned: true)
        }) == 0)
        try f.store.set(f.parent, pinned: false)
        let recent = NativeRetentionStore(account: "fixture", base: f.base, clock: { f.epoch.addingTimeInterval(799 * 3600) })
        #expect(await f.evictions(hours: 24, elapsed: 800 * 3600, onResolve: {
            recent.recordAccess(f.file)
        }) == 0)
        #expect(await f.evictions(hours: 24, elapsed: 800 * 3600) == 0)
    }

    @Test func cancelledAndDeferredEvictionsCanRetryAndAnIncomingPinWins() async throws {
        let f = try RetentionFixture()
        defer { f.clean() }
        f.store.recordAccess(f.file)
        let cancelled = await Task {
            await f.evictions(hours: 24, elapsed: 90_000, onResolve: {
                withUnsafeCurrentTask { $0?.cancel() }
            })
        }.value
        #expect(cancelled == 0)
        #expect(await f.evictions(hours: 24, elapsed: 90_000, onEvict: {
            throw CocoaError(.fileWriteUnknown)
        }) == 1)
        var restored = 0
        #expect(await f.evictions(hours: 24, elapsed: 90_000, onEvict: {
            try f.store.set(f.parent, pinned: true)
        }, onDownload: { restored += 1 }) == 1)
        #expect(restored == 1)
        #expect(await f.evictions(hours: 24, elapsed: 90_000) == 0)
        try f.store.set(f.parent, pinned: false)
        #expect(await f.evictions(hours: 24, elapsed: 90_000) == 1)
        #expect(await f.evictions(hours: 24, elapsed: 90_000) == 0)
    }
}

private struct RetentionFixture {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let epoch = Date(timeIntervalSince1970: 1_500_000_000)
    let file = NSFileProviderItemIdentifier("file")
    let parent = NSFileProviderItemIdentifier("folder")
    let store: NativeRetentionStore
    let url: URL

    init() throws {
        let firstRead = epoch
        store = NativeRetentionStore(account: "fixture", base: base, clock: { firstRead })
        url = base.appendingPathComponent("sample")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try Data([1]).write(to: url)
        try setFileReadTime(epoch)
    }

    func setFileReadTime(_ date: Date) throws {
        let timestamp = timeval(tv_sec: Int(date.timeIntervalSince1970), tv_usec: 0)
        let times = [timestamp, timestamp]
        guard times.withUnsafeBufferPointer({ utimes(url.path, $0.baseAddress) }) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    func clean() { try? FileManager.default.removeItem(at: base) }

    func evictions(hours: Int, elapsed: TimeInterval, onResolve: () throws -> Void = {},
                   onEvict: () throws -> Void = {}, onDownload: () -> Void = {}) async -> Int {
        var calls = 0
        let cutoff = FinderCacheRetention.cutoff(at: epoch.addingTimeInterval(elapsed), maxAgeHours: hours)
        await store.prune(before: cutoff, ancestors: { $0 == parent ? [parent, .rootContainer] : [$0, parent, .rootContainer] },
                          visibleURL: { id in
                              if id == parent { return base }
                              try onResolve()
                              return url
                          },
                          evict: { _ in calls += 1; try onEvict() }, download: { _ in onDownload() })
        return calls
    }
}
