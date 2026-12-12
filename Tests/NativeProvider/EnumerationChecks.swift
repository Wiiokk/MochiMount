import FileProvider
import Foundation

/// No provider registration, credentials or networking. Both the index and cursor storage are temporary.
@main enum EnumerationChecks {
    static func main() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let domain = NSFileProviderDomain(identifier: .init("synthetic"), displayName: "Test")
        let endpoint = URL(string: "https://dav.invalid/allowed")!
        let index = NativeProviderIndex(account: "synthetic", base: base)
        func entry(_ url: URL, folder: Bool) -> DAVEntry {
            DAVEntry(url: url, name: url.lastPathComponent, isDirectory: folder, size: folder ? nil : 7,
                     createdAt: nil, modifiedAt: Date(timeIntervalSince1970: 100), etag: "\"one\"")
        }
        let folders = (0..<8).map { entry(endpoint.appendingPathComponent("dir-\($0)"), folder: true) }
        let ids = try index.remember(folders, endpoint: endpoint, completeDirectory: endpoint)
        for folder in folders {
            _ = try index.remember([entry(folder.url.appendingPathComponent("child"), folder: false)],
                                   endpoint: endpoint, completeDirectory: folder.url)
        }
        let when = Date().addingTimeInterval(120)
        let favorites = [ids[7].0, ids[5].0]
        let first = try index.dueDirectories(endpoint: endpoint, now: when, preferred: favorites)
        precondition(first.prefix(2).map { $0.0 } == favorites)
        let next = try index.dueDirectories(endpoint: endpoint, now: when)
        let last = try index.dueDirectories(endpoint: endpoint, now: when)
        precondition(Set((first + next + last).map { $0.0 }).count == 9)
        let remaining = try index.dueDirectories(endpoint: endpoint, now: when)
        precondition(remaining.isEmpty)
        _ = try index.remember([], endpoint: endpoint, completeDirectory: folders[1].url)
        let known = try index.known(endpoint: endpoint)
        precondition(known.count == 15 && !known.contains { $0.2.url == folders[1].url.appendingPathComponent("child") })
        let firstChild = known.first { !$0.2.isDirectory }!
        let file = try index.isKnownFile(firstChild.0)
        let folder = try index.isKnownFile(ids[0].0)
        precondition(file && !folder)
        let selectedFolder = ids[0].0
        for chosen in [firstChild.0, selectedFolder] {
            let inspect = try index.issueVerification(for: chosen, purpose: "fileinfo")
            let target = try index.consumeVerification(inspect, endpoint: endpoint)
            precondition(target.purpose == "fileinfo" && target.itemID == chosen.rawValue)
            do { _ = try index.consumeVerification(inspect, endpoint: endpoint); fatalError("inspection ticket replayed") } catch { }
        }
        let huge = NativeProviderIndex(account: "search-fixture", base: base)
        let fixture = (0..<10_113).map { entry(endpoint.appendingPathComponent("资料 + \($0).pdf"), folder: false) }
        _ = try huge.remember(fixture, endpoint: endpoint)
        var cursor = ""
        var seenPages = Set<String>()
        while true {
            let page = try huge.searchPage(after: cursor)
            guard let last = page.last else { break }
            precondition(page.count <= 256 && last.1 != cursor)
            for (_, path, _) in page { precondition(seenPages.insert(path).inserted) }
            cursor = last.1
        }
        precondition(seenPages.count == fixture.count)
        print("Finder file and folder information tickets, 10113 paged metadata items verified")
        let scanTicket = try index.issueVerification(for: selectedFolder, purpose: "scanfolder")
        let scanTarget = try index.consumeVerification(scanTicket, endpoint: endpoint)
        precondition(scanTarget.purpose == "scanfolder")
        do { _ = try index.issueVerification(for: firstChild.0, purpose: "watchfolder"); fatalError("file accepted as folder") } catch { }
        do { _ = try index.issueVerification(for: selectedFolder); fatalError("folder accepted for file verification") } catch { }
        let checkIndex = NativeProviderIndex(account: "verification", base: base)
        let otherAccount = NativeProviderIndex(account: "other", base: base)
        let original = entry(endpoint.appendingPathComponent("original"), folder: false)
        let stableID = try checkIndex.remember([original], endpoint: endpoint)[0].0
        let proof = UploadFingerprint(bytes: 7, sha256: Data(repeating: 0x44, count: 32))
        let oldTicket = try checkIndex.issueVerification(for: stableID)
        let legacy = try checkIndex.consumeVerification(oldTicket, endpoint: endpoint)
        precondition(legacy.baseline == nil)
        try checkIndex.recordUpload(proof, for: stableID)
        let moved = endpoint.appendingPathComponent("renamed")
        let ticket = try checkIndex.issueVerification(for: stableID)
        try checkIndex.relocate(stableID, to: moved, endpoint: endpoint)
        do { _ = try otherAccount.consumeVerification(ticket, endpoint: endpoint); fatalError("ticket crossed accounts") } catch { }
        let reopenedIndex = NativeProviderIndex(account: "verification", base: base)
        let v1 = Data([1]), v2 = Data([2]), v3 = Data([3])
        try checkIndex.rememberRename(stableID, at: moved, endpoint: endpoint, from: v1, to: v2, now: when)
        func follows(_ idx: NativeProviderIndex, _ path: URL, _ from: Data, _ live: Data, seconds: Double = 1) throws -> Bool {
            try idx.followsRename(stableID, at: path, endpoint: endpoint, base: from, live: live, now: when.addingTimeInterval(seconds))
        }
        let accepted = try follows(reopenedIndex, moved, v1, v2)
        let stale = try follows(checkIndex, moved, v1, v3)
        let elsewhere = try follows(checkIndex, original.url, v1, v2)
        let expiredRename = try follows(checkIndex, moved, v1, v2, seconds: 901)
        let cross = try follows(otherAccount, moved, v1, v2)
        precondition(accepted && !stale && !elsewhere && !expiredRename && !cross)
        try reopenedIndex.recordUpload(proof, for: stableID)
        let afterEdit = try follows(checkIndex, moved, v1, v2)
        precondition(!afterEdit)
        let target = try reopenedIndex.consumeVerification(ticket, endpoint: endpoint)
        precondition(target.remote == moved && target.previousPath == original.url && target.baseline?.fingerprint == proof)
        do { _ = try checkIndex.consumeVerification(ticket, endpoint: endpoint); fatalError("ticket replayed") } catch { }
        let expired = try checkIndex.issueVerification(for: stableID, now: Date(timeIntervalSince1970: 100))
        do { _ = try checkIndex.consumeVerification(expired, endpoint: endpoint); fatalError("expired ticket accepted") } catch { }
        try checkIndex.forget(stableID)
        let reused = try checkIndex.remember([entry(moved, folder: false)], endpoint: endpoint)[0].0
        let empty = try checkIndex.consumeVerification(checkIndex.issueVerification(for: reused), endpoint: endpoint)
        precondition(empty.baseline == nil && empty.previousPath == nil)
        let anchor = try index.saveSnapshot(["a": "one"], in: .workingSet)
        let unchanged = try index.saveSnapshot(["a": "one"], in: .workingSet)
        precondition(anchor == unchanged)
        let changed = try index.saveSnapshot(["a": "two"], in: .workingSet)
        let retained = try index.snapshot(anchor, in: .workingSet)
        precondition(changed != anchor && retained["a"] == "one")

        func store() -> ProviderPages { ProviderPages(account: "synthetic", container: .workingSet, base: base) }
        let large = Dictionary(uniqueKeysWithValues: (0..<2500).map { ("id-" + String($0), String(repeating: "s", count: 88) + String($0)) })
        let largeAnchor = try index.saveSnapshot(large, in: .workingSet)
        let issued = index.latest(.workingSet)
        precondition(issued == largeAnchor)
        for i in 0..<30 { _ = try index.saveSnapshot(["scan": String(i)], in: .workingSet) }
        let resumed = try NativeProviderIndex(account: "synthetic", base: base).snapshot(largeAnchor, in: .workingSet)
        precondition(resumed == large)
        var rows: [ProviderPages.Row] = []
        for i in 0..<2049 {
            if i.isMultiple(of: 6) { rows.append(.init(deleted: String(i))); continue }
            let item = try ProviderItem(id: .init(String(i)), parent: .rootContainer,
                                        entry: entry(endpoint.appendingPathComponent(String(i)), folder: false),
                                        domain: domain, readOnly: false, cachedLocal: ProviderLocalMetadata(), cachedPinned: false)
            rows.append(.init(item))
        }
        var page = try store().start(rows: rows, kind: .changes, limit: 73, anchor: changed.rawValue)
        var values: [String] = []
        repeat {
            precondition(page.rows.count <= 73 && page.anchor == changed.rawValue)
            values += page.rows.map(\.id)
            guard let cursor = page.next else { break }
            precondition(cursor.count <= 500)
            do { _ = try store().resume(cursor,kind: .items); fatalError("accepted cross-kind cursor") } catch { }
            let replay = try store().resume(cursor, kind: .changes)
            page = try store().resume(cursor, kind: .changes)
            precondition(replay.rows.map(\.id) == page.rows.map(\.id))
        } while true
        precondition(values == (0..<2049).map(String.init))
        let other = ProviderPages(account: "synthetic", container: .rootContainer, base: base)
        let token = try store().start(rows: rows, kind: .items, limit: 15, anchor: changed.rawValue).next!
        do { _ = try other.resume(token,kind: .items); fatalError("accepted cross-folder cursor") } catch { }
        print("2049 items and changes paged; cursor restart/replay, visited-directory rotation, deletion and anchors verified")
    }
}
