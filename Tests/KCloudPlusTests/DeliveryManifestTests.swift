import Foundation
import Testing
@testable import KCloudPlus

struct DeliveryManifestTests {
    private let endpoint = URL(string: ConnectionProfile.defaultEndpoint)!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private struct Files {
        let base: URL
        let source: URL
        let finder: URL
        let item: URL
        init() throws {
            base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            source = base.appendingPathComponent("本机/Report", isDirectory: true)
            finder = base.appendingPathComponent("目标", isDirectory: true)
            item = source.appendingPathComponent("notes.txt")
            try FileManager.default.createDirectory(at: source.appendingPathComponent("空目录"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: finder, withIntermediateDirectories: true)
            try Data("abc".utf8).write(to: item)
        }
    }
    private func prepare(_ f: Files) async throws -> DeliveryManifest {
        let skipped = f.base.appendingPathComponent("无需上传.pdf")
        try Data([5]).write(to: skipped)
        var plan = try await UploadPreflight.inspect(sources: [f.source, skipped], destination: f.finder, root: f.finder, endpoint: endpoint)
        plan.items[1].selected = false
        var report = try await DeliveryManifest.prepare(plan, account: "local-tenant", hashContents: true)
        report.markSubmitted([plan.items[0].id], now: now.addingTimeInterval(-60))
        return report
    }
    private func entry(_ path: String, directory: Bool = false, size: Int64? = nil) -> DAVEntry {
        let url = endpoint.appendingPathComponent(path)
        return DAVEntry(url: url, name: url.lastPathComponent, isDirectory: directory, size: size, createdAt: nil, modifiedAt: nil, etag: nil)
    }
    private func listing(_ path: [String]) -> [DAVEntry] {
        if path.isEmpty { return [entry("Report", directory: true), entry("keep.txt", size: 1)] }
        return [entry("Report/空目录", directory: true), entry("Report/notes.txt", size: 3)]
    }

    @Test func auditRegressionMismatchThenMissing() async throws {
        let f = try Files()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let initial = try await prepare(f)
        let wrong = try await initial.audit(deep: true, now: now, list: { listing($0) }, verify: {_,_ in false})
        let next = try await wrong.audit(deep: false, now: now.addingTimeInterval(150), list: {listing($0).filter{$0.name != "notes.txt"}},verify: {_,_ in false})
        let clean = try await initial.audit(deep: false, now: now.addingTimeInterval(150), list: {listing($0).filter{$0.name != "notes.txt"}},verify: {_,_ in false})
        #expect(wrong.grouped[.wrongContent] == 1)
        #expect(clean.grouped[.missing] == 1)
        #expect(next.grouped[.missing] == 1)
    }

    @Test func preservesSkippedAndEmptyDirectoriesAndSeparatesContentEvidence() async throws {
        let f = try Files()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let manifest = try await prepare(f)
        #expect(manifest.items.count == 4 && manifest.totalBytes == 3)
        #expect(manifest.grouped[.skipped] == 1)
        let digest = try await ManagedUpload.fingerprint(f.item)
        let bad = try await manifest.audit(deep: true, now: now, list: { listing($0) }, verify: { _, proof in
            #expect(proof == digest)
            return false
        })
        #expect(bad.grouped[.present] == 2 && bad.grouped[.wrongContent] == 1)
        let stale = try await bad.audit(deep: false, now: now, list: { listing($0) }, verify: { _, _ in Issue.record(); return true })
        #expect(stale.grouped[.wrongContent] == 1)
        let good = try await stale.audit(deep: true, now: now, list: { listing($0) }, verify: { _, _ in true })
        #expect(good.grouped[.verified] == 1 && good.pending == 0)
        let archive = DeliveryArchive(base: f.base.appendingPathComponent("reports"))
        try await archive.save(good)
        let directories = try FileManager.default.contentsOfDirectory(at: f.base.appendingPathComponent("reports"), includingPropertiesForKeys: nil)
        let invalid = try #require(directories.first).appendingPathComponent(UUID().uuidString + ".json")
        try Data("{broken".utf8).write(to: invalid)
        let history = try await archive.history(good.account)
        #expect(history.reports.map(\.id) == [good.id] && history.damaged == 1)
        #expect(try Data(contentsOf: invalid) == Data("{broken".utf8))
        let reloaded = try await archive.get(account: good.account, id: good.id)
        #expect(reloaded.grouped == good.grouped)
        #expect(try await archive.load("different").isEmpty)
        let report = String(decoding: try good.exported(), as: UTF8.self)
        #expect(!report.contains(good.account) && !report.contains(f.base.path) && report.contains(digest.hex))
        try await archive.remove(good)
        #expect(try await archive.load(good.account).isEmpty)
    }

    @Test func missingIsNeverInferredFromTruncationAuthorizationOrTypeConflict() async throws {
        let f = try Files()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let m = try await prepare(f)
        let unknown = try await m.audit(deep: false, now: now, list: { _ in throw DAVFileError.malformed }, verify: { _,_ in false })
        #expect(unknown.grouped[.unknown] == 3 && unknown.grouped[.missing] == nil)
        let conflict = try await m.audit(deep: false, now: now, list: { _ in [entry("Report", size: 3)] }, verify: { _,_ in false })
        #expect(conflict.grouped[.wrongType] == 1 && conflict.grouped[.unknown] == 2)
        let waiting = try await m.audit(deep: false, now: now.addingTimeInterval(-55), list: { _ in [] }, verify: { _,_ in false })
        #expect(waiting.grouped[.waiting] == 3)
        let foreign = DAVAccessCredentials(endpoint: endpoint, username: "test", password: "", connectionID: "another")
        await #expect(throws: DAVFileError.invalidPath) { try await m.audit(credentials: foreign, deep: false) }
    }

    @Test func repairsOnlyMissingBranchesRefusingChangedSourceOrPendingFinderCopy() async throws {
        let f = try Files()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let m = try await prepare(f)
        let missing = try await m.audit(deep: false, now: now, list: { path in
            listing(path).filter { $0.isDirectory }
        }, verify: { _, _ in false })
        let parent = try #require(m.items.first?.parent)
        let leaf = try #require(missing.missingBranches(parent: parent).first)
        #expect(leaf.name == "Report/notes.txt")
        let dest = f.finder.appendingPathComponent("Report")
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: false)
        let plan = try await missing.repairPlan(leaf, original: f.source, destination: dest, root: f.finder, endpoint: endpoint)
        let copy = try await plan.deliver(plan.items[0]) {}
        #expect(try Data(contentsOf: copy) == Data("abc".utf8))
        await #expect(throws: (any Error).self) {
            try await missing.repairPlan(leaf, original: f.source, destination: dest, root: f.finder, endpoint: endpoint)
        }
        try FileManager.default.removeItem(at: copy)
        try Data("bbb".utf8).write(to: f.item)
        await #expect(throws: (any Error).self) {
            try await missing.repairPlan(leaf, original: f.source, destination: dest, root: f.finder, endpoint: endpoint)
        }
    }

    @Test func corruptedJournalCannotEscapeRootOrRemapASourceToAnotherFolder() async throws {
        let f = try Files()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let m = try await prepare(f)
        let leaf = try #require(m.items.first(where: { $0.original == "notes.txt" }))
        for target in [[".."], ["a/b"], ["MochiMount-回收区-" + UUID().uuidString]] {
            let invalid = DeliveryManifest(id: m.id, account: m.account, target: target, created: m.created, items: m.items)
            #expect(throws: DAVFileError.invalidPath) { try invalid.validate() }
        }
        for path in [["..", "notes.txt"], ["another", "notes.txt"], ["Report", "a/b"]] {
            var altered = m
            altered.items.removeAll { $0.id == leaf.id }
            altered.items.append(.init(parent: leaf.parent, path: path, original: leaf.original,
                                       stamp: leaf.stamp, proof: leaf.proof, result: .missing))
            #expect(throws: DAVFileError.invalidPath) { try altered.validate() }
        }
    }

    @Test func repairsNestedNamesWithoutChangingOriginalOrOverwritingValidSibling() async throws {
        let f = try Files()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let nested = f.source.appendingPathComponent("附件?")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data([1]).write(to: nested.appendingPathComponent("bad?.txt"))
        try Data([2]).write(to: nested.appendingPathComponent("bad_.txt"))
        var plan = try await UploadPreflight.inspect(sources: [f.source], destination: f.finder, root: f.finder, endpoint: endpoint)
        #expect(!plan.items[0].canSelect)
        plan.repairNames()
        let row = plan.items[0]
        #expect(row.renames.count == 2 && row.selected)
        let report = try await DeliveryManifest.prepare(plan, account: "one", hashContents: true)
        #expect(report.items.contains { $0.name == "Report/附件_/bad_ (2).txt" })
        let target = try await plan.deliver(row) {}
        #expect(try Data(contentsOf: target.appendingPathComponent("附件_/bad_ (2).txt")) == Data([1]))
        #expect(try Data(contentsOf: target.appendingPathComponent("附件_/bad_.txt")) == Data([2]))
        #expect(try Data(contentsOf: nested.appendingPathComponent("bad?.txt")) == Data([1]))
    }

    @Test func watchNotificationKindsFilterAfterFirstSuccessfulSnapshot() throws {
        var watch = CloudFolderWatch(id: UUID(), url: endpoint)
        watch.notificationKinds = ["修改", "新增"]
        #expect(watch.accept([entry("old", size: 1), entry("new", size: 1)], at: now).isEmpty)
        let next = watch.accept([entry("new", size: 2), entry("other", size: 2)], at: now)
        #expect(next == ["修改": 1, "新增": 1])
        #expect(watch.changes.count == 3)
    }
}

extension DeliveryManifestTests {
    @Test func historicalMismatchSurvivesMissingAndRequiresNewContentEvidence() async throws {
        let f = try Files()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let initial = try await prepare(f)
        let wrong = try await initial.audit(deep: true, now: now, list: { listing($0) }, verify: { _, _ in false })
        let missing = try await wrong.audit(deep: false, now: now, list: { listing($0).filter(\.isDirectory) }, verify: { _, _ in false })
        let leaf = try #require(missing.items.first(where: { $0.original == "notes.txt" }))
        #expect(leaf.result == .missing && leaf.mismatch == true && leaf.contentChecked == now)
        let stale = try await missing.audit(deep: false, now: now, list: { listing($0) }, verify: { _, _ in true })
        #expect(stale.grouped[.wrongContent] == 1)
        let verified = try await stale.audit(deep: true, now: now, list: { listing($0) }, verify: { _, _ in true })
        let metadata = try await verified.audit(deep: false, now: now.addingTimeInterval(60), list: { listing($0) }, verify: { _, _ in true })
        let recent = try #require(metadata.items.first(where: { $0.original == "notes.txt" }))
        #expect(recent.contentChecked == now && recent.result == .size && recent.mismatch == false)
    }

    @Test func listOnlyChecksCanResumePartialFolderWithoutCertifyingUnsubmittedBytes() async throws {
        let f = try Files()
        defer { try? FileManager.default.removeItem(at: f.base) }
        var report = try await prepare(f)
        let parent = try #require(report.items.first?.parent)
        for i in report.items.indices where report.items[i].result == .waiting { report.items[i].result = .stopped }
        report.acknowledge(.directory("空目录"), parent: parent, verified: false)
        #expect(report.grouped[.waiting] == 2 && report.grouped[.stopped] == 1)
        let checked = try await report.audit(deep: false, now: now, list: { listing($0) }, verify: { _, _ in false })
        #expect(checked.grouped[.present] == 2 && checked.grouped[.stopped] == 1)
        #expect(checked.shouldRecheck)
    }

    @Test func excludingTemporaryCopiesNeverChangesSourceOrManifestScope() async throws {
        let f = try Files()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let temporary = f.source.appendingPathComponent("~$Document.docx")
        try Data("123".utf8).write(to: temporary)
        var plan = try await UploadPreflight.inspect(sources: [f.source], destination: f.finder, root: f.finder, endpoint: endpoint)
        #expect(plan.plannedBytes == 6)
        plan.items[0].omitTemporary = true
        #expect(plan.plannedBytes == 3)
        let manifest = try await DeliveryManifest.prepare(plan, account: "demo", hashContents: true)
        #expect(manifest.grouped[.skipped] == 1)
        let url = try await plan.deliver(plan.items[0]) {}
        #expect(try Data(contentsOf: temporary) == Data("123".utf8))
        #expect(!FileManager.default.fileExists(atPath: url.appendingPathComponent(temporary.lastPathComponent).path))
    }
}
