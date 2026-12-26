import FileProvider
import Foundation
import UniformTypeIdentifiers

// The production broker entry point is not linked in this isolated executable.
struct CloudFailure: Error { init(_ message: String) {} }

private final class SampleItem: NSObject, NSFileProviderItem {
    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let contentType: UTType
    let uploadingError: Error?
    let isUploading: Bool
    let filename: String

    init(_ id: String, parent: NSFileProviderItemIdentifier = .rootContainer, type: UTType = .data,
         failed: Bool = true, running: Bool = false) {
        itemIdentifier = .init(id)
        parentItemIdentifier = parent
        contentType = type
        uploadingError = failed ? URLError(.timedOut) : nil
        isUploading = running
        filename = "fixture-" + id
    }
}

private final class PendingFixture: NSObject, NSFileProviderEnumerator {
    var pages: [[NSFileProviderItem]]
    var firstSeen = false
    private(set) var invalidated = false
    init(_ pages: [[NSFileProviderItem]]) { self.pages = pages }
    func invalidate() { invalidated = true }
    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        if !firstSeen {
            precondition(page.rawValue.isEmpty)
            firstSeen = true
        }
        observer.didEnumerate(pages.removeFirst())
        observer.finishEnumerating(upTo: pages.isEmpty ? nil : NSFileProviderPage(Data([UInt8(pages.count)])))
    }
}

@main enum IssueChecks {
    @MainActor static func main() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let domain = NSFileProviderDomain(identifier: .init(UUID().uuidString), displayName: "Fixture")
        let store = ProviderActivity(notificationName: .init("test.issues." + UUID().uuidString), directory: { _ in directory })
        func rows() throws -> [NativeIssueRecord] { try JSONDecoder().decode([NativeIssueRecord].self, from: store.snapshot(domain)) }
        let parent = NSFileProviderItemIdentifier.rootContainer
        let item = SampleItem("original")
        let conflict = SampleItem("sibling")
        let context = ProviderIssueContext(itemID: item.itemIdentifier.rawValue, parentID: parent.rawValue)
        let copy = ProviderTransferProgress(domain, item.filename, direction: .upload, activity: store, context: context)
        let download = UUID()
        store.setDownload(domain, id: download, progress: Progress(totalUnitCount: 1))
        precondition(store.hasRunningWork(domain))
        store.setDownload(domain, id: download, progress: nil)
        precondition(!store.hasRunningWork(domain))
        let idleBytes = try store.snapshot(domain)
        copy.savedConflict(conflict)
        let busyBytes = try store.snapshot(domain)
        let repeated = try store.snapshot(domain)
        precondition(busyBytes != idleBytes && repeated == busyBytes)
        precondition(store.hasRunningWork(domain))
        let crash = ProviderActivity(directory: { _ in directory })
        let saved = try JSONDecoder().decode([NativeIssueRecord].self, from: crash.snapshot(domain))[0]
        precondition(saved.state == "failed" && saved.issueKind == "conflictCopy" && saved.conflictItemID == conflict.itemIdentifier.rawValue)
        copy.finish() // A verified copy from an earlier attempt requires no second PUT.
        precondition(!store.hasRunningWork(domain))
        let initial = try rows()
        let problem = initial[0]
        let pair = try store.conflictItems(domain, id: problem.id)
        precondition(pair?.original == item.itemIdentifier && pair?.copy == conflict.itemIdentifier)
        let unrelated = try store.conflictItems(domain, id: UUID())
        precondition(unrelated == nil)
        precondition(problem.isIssue && problem.state == "succeeded" && problem.issueKind == "conflictCopy")
        precondition(problem.targets(conflict: true).map(\.id) == [conflict.itemIdentifier] && problem.retryKind == nil)
        precondition(problem.targets(conflict: false).map(\.id) == [item.itemIdentifier, parent])
        let failure = ProviderTransferProgress(domain, item.filename, direction: .download, activity: store, context: context)
        failure.finish(URLError(.timedOut), retryKind: "download")
        let pending = try rows()
        let old = pending[0]
        let target = try old.retryTarget(in: pending)
        precondition(target.id == item.itemIdentifier && !target.uploading)
        for _ in 0..<65 {
            store.record(domain: domain, id: UUID(), name: "other synthetic operation", state: "succeeded")
        }
        let afterTraffic = try rows()
        precondition(afterTraffic.count == 62 && afterTraffic.contains { $0.id == old.id })
        let successful = ProviderTransferProgress(domain, item.filename, direction: .download, activity: store, context: context)
        successful.update(4, 4)
        successful.finish()
        let resolved = try rows()
        let prior = resolved.first { $0.id == old.id }!
        precondition(prior.resolvedBy == resolved[0].id && prior.retryKind == nil && (try? old.retryTarget(in: resolved)) == nil)
        let create = ProviderTransferProgress(domain, "new", direction: .upload, activity: store, context: .init(parentID: parent.rawValue))
        create.finish(URLError(.timedOut), retryKind: "upload")
        let created = try rows()[0]
        precondition(created.retryKind == nil && created.targets(conflict: false).first?.folder == true)
        let unsafe = ProviderTransferProgress(domain, item.filename, direction: .upload, activity: store, context: context)
        unsafe.update(2, 8)
        unsafe.checkpoint("replacement already started")
        unsafe.finish(URLError(.timedOut), retryKind: "upload")
        let unsafeRecord = try rows()[0]
        precondition(unsafeRecord.retryKind == nil)
        let interrupted = UUID()
        store.record(domain: domain, id: interrupted, name: "interrupted", direction: .download, context: context)
        let reopened = ProviderActivity(directory: { _ in directory })
        let persisted = try JSONDecoder().decode([NativeIssueRecord].self, from: reopened.snapshot(domain))
        let resumed = persisted.first { $0.id == interrupted }!
        precondition(resumed.issueKind == "interrupted" && resumed.retryKind == "download")
        let noChanges = try await SystemSetPage.pendingUpload(nil, enumerator: PendingFixture([[], []]))
        let pendingFolder = try await SystemSetPage.pendingUpload(nil, enumerator: PendingFixture([[], [SampleItem("folder", type: .folder)]]))
        let pendingUpload = try await SystemSetPage.pendingUpload(nil, enumerator: PendingFixture([[SampleItem("file", running: true)]]))
        precondition(!noChanges && pendingFolder && pendingUpload)
        let related = PendingMembership([SampleItem("active", parent: .init("team"), running: true),
                                         SampleItem("doc", parent: .init("archive"), failed: false)])
        precondition(related.count == 2 && related.uploading == 1 && related.errors == 1)
        precondition(!related.excludes(item: "active", parent: "elsewhere", name: "renamed"))
        precondition(!related.excludes(item: "different", parent: "team", name: "FIXTURE-ACTIVE"))
        precondition(!related.excludes(item: "archive", parent: "work", name: "album"))
        precondition(!related.excludes(item: "leaf", parent: "active", name: "text"))
        precondition(related.excludes(item: "different", parent: "other", name: "fixture-active"))
        precondition(!related.excludes(item: "different", parent: "", name: "bad"))
        let notes = ProviderActivity(notificationName: .init("local.note.\(UUID())"), directory: { _ in directory.appendingPathComponent("notes") })
        let notesDir = directory.appendingPathComponent("notes")
        try FileManager.default.createDirectory(at: notesDir, withIntermediateDirectories: true)
        let accepted = UUID(), inProgress = UUID(), payload = UUID(), sourced = UUID(), unlisted = UUID(), collision = UUID()
        for (event, target, op, source) in [
            (accepted, "former", "metadata", nil as String?), (inProgress, "active", "rename", nil),
            (payload, "photo", "create", nil), (sourced, "target", "createFolder", "origin"),
            (unlisted, "unlisted", "rename", nil), (collision, "renamed", "createFolder", nil)
        ] {
            notes.record(domain: domain, id: event, name: op == "createFolder" ? "fixture-active" : target,
                         state: "failed", message: op == "createFolder" ? "目标文件夹中已有同名项目" : "操作失败",
                         context: .init(itemID: target, parentID: "team", operation: op, sourceUploadID: source))
        }
        let original = try notes.snapshot(domain)
        let requested: Set<UUID> = [accepted, inProgress, payload, sourced, collision]
        let historical = try notes.inactiveNotes(domain, ids: requested) { id, parent, name in
            related.excludes(item: id ?? "", parent: parent, name: name)
        }
        let afterReview = try notes.snapshot(domain)
        precondition(historical == [accepted] && afterReview == original)
        let absent = try notes.inactiveNotes(domain, ids: requested) { _, _, _ in throw NSFileProviderError(.noSuchItem) }
        precondition(absent.isEmpty)
        print("History review preserves pending targets, folders with an origin, same-name siblings, failed content and the original log.")
        let other = SampleItem("unrelated")
        for (pages, expected) in [
            ([[other], [item]], true), ([[other], [SampleItem("original", failed: false)]], false),
            ([[SampleItem("original", running: true)]], false), ([[SampleItem("original", parent: .trashContainer)]], false),
            ([[SampleItem("original", type: .folder)]], false), ([[other]], false)
        ] {
            let enumerator = PendingFixture(pages)
            let matched = try await SystemSetPage.pendingUpload(item.itemIdentifier, enumerator: enumerator)
            precondition(matched == expected && enumerator.invalidated)
        }
        let confirmed = ProviderTransferProgress(domain, item.filename, direction: .upload, activity: store,
            context: .init(itemID: item.itemIdentifier.rawValue, operation: "create"))
        confirmed.update(4, 4)
        let evidence = UploadConfirmation(name: item.filename, bytes: 4, confirmedAt: Date(), etag: "\"version\"", modifiedAt: nil)
        confirmed.finish(confirmedUpload: evidence)
        let confirmedID = try rows()[0].id
        let withdrawn = ProviderTransferProgress(domain, "withdrawn", direction: .upload, activity: store)
        withdrawn.update(0, 9)
        withdrawn.finish(CocoaError(.fileReadNoSuchFile), sourceRemoved: true)
        let stopped = try rows()[0]
        precondition(stopped.state == "cancelled" && !stopped.isIssue)
        let legacy = UUID(), foreign = UUID(), content = UUID(), differentSource = UUID(), success = UUID(), flagged = UUID()
        func folder(_ parent: String, source: String? = nil) -> ProviderIssueContext {
            .init(parentID: parent, operation: "createFolder", sourceUploadID: source)
        }
        store.record(domain: domain, id: legacy, name: "新建", state: "failed", context: folder("parent"))
        store.record(domain: domain, id: foreign, name: "新建", state: "failed", context: folder("elsewhere"))
        store.record(domain: domain, id: differentSource, name: "新建", state: "failed", context: folder("parent", source: "other"))
        store.record(domain: domain, id: flagged, name: "新建", state: "failed", context: folder("parent"), issueKind: "warning")
        store.record(domain: domain, id: content, name: "新建", state: "failed",
                     context: .init(parentID: "parent", operation: "create"))
        store.record(domain: domain, id: success, name: "新建", state: "succeeded",
                     context: .init(itemID: "new-id", parentID: "parent", operation: "createFolder", sourceUploadID: "same"))
        for _ in 0..<70 {
            store.record(domain: domain, id: UUID(), name: "later", direction: .download, state: "succeeded")
        }
        let restarted = ProviderActivity(directory: { _ in directory })
        let afterPruning = try JSONDecoder().decode([NativeIssueRecord].self, from: restarted.snapshot(domain))
        precondition(!afterPruning.contains { $0.id == success })
        precondition(afterPruning.contains { $0.id == legacy && $0.resolvedBy == success })
        for id in [foreign, content, differentSource, flagged] {
            precondition(afterPruning.contains { $0.id == id && $0.resolvedBy == nil })
        }
        print("Folder retry survives 70 subsequent downloads and relaunch without hiding other sources, warnings or file failures.")
        let targets = try restarted.uploadTargets(domain, ids: [confirmedID, stopped.id, unsafeRecord.id])
        precondition(targets.count == 1 && targets[confirmedID]?.item == item.itemIdentifier &&
            targets[confirmedID]?.confirmation == evidence)
        let refused = ProviderIssueContext(itemID: "folder-A", parentID: "parent-A", operation: "delete")
        let unrelatedDelete = ProviderIssueContext(itemID: "folder-B", parentID: "parent-B", operation: "delete")
        let legacyMessage = "访达写入已暂停。请在 MochiMount 的“最近删除”中复核异常操作，原件仍保留。"
        restarted.record(domain: domain, id: UUID(), name: "same", state: "failed", message: legacyMessage,
                         recoveryOnly: true, context: refused)
        restarted.record(domain: domain, id: UUID(), name: "same", state: "failed", message: "连接中断",
                         recoveryOnly: true, context: unrelatedDelete)
        let replay = ProviderActivity(directory: { _ in directory })
        let reject = try replay.hasRejectedDeletion(domain, item: "folder-A") { fatalError("exact ID does not need lookup") }
        let child = try replay.hasRejectedDeletion(domain, item: "leaf") { ["subfolder", "folder-A"] }
        let foreignDelete = try replay.hasRejectedDeletion(domain, item: "folder-B") { ["parent-B"] }
        precondition(reject && child && !foreignDelete)
        replay.rejectedDeletion(domain, context: refused)
        let again = ProviderActivity(directory: { _ in directory })
        let replayed = try again.hasRejectedDeletion(domain, item: "folder-A") { [] }
        precondition(!replayed)
        again.record(domain: domain, id: UUID(), name: "other", state: "failed", message: "refused",
                     recoveryOnly: true, context: refused, issueKind: "deletionRefused")
        let structured = try again.hasRejectedDeletion(domain, item: "folder-A") { [] }
        precondition(structured)
        print("Delayed deletes rejected by stable ID after restart, including children. Other folders and unrelated failures unaffected.")
        print("Verified issue identity, conflict-copy reveal, retry eligibility, recovery and retention, and six paginated pending-upload cases.")
    }
}
