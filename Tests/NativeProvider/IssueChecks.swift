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
    private(set) var invalidated = false
    init(_ pages: [[NSFileProviderItem]]) { self.pages = pages }
    func invalidate() { invalidated = true }
    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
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
        copy.savedConflict(conflict)
        let crash = ProviderActivity(directory: { _ in directory })
        let saved = try JSONDecoder().decode([NativeIssueRecord].self, from: crash.snapshot(domain))[0]
        precondition(saved.state == "failed" && saved.issueKind == "conflictCopy" && saved.conflictItemID == conflict.itemIdentifier.rawValue)
        copy.finish() // A verified copy from an earlier attempt requires no second PUT.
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
        let other = SampleItem("unrelated")
        for (pages, expected) in [
            ([[other], [item]], true), ([[other], [SampleItem("original", failed: false)]], false),
            ([[SampleItem("original", running: true)]], false), ([[SampleItem("original", parent: .trashContainer)]], false),
            ([[SampleItem("original", type: .folder)]], false), ([[other]], false)
        ] {
            let enumerator = PendingFixture(pages)
            let matched = try await DomainManager.pendingUpload(item.itemIdentifier, enumerator: enumerator)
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
        let restarted = ProviderActivity(directory: { _ in directory })
        let targets = try restarted.uploadTargets(domain, ids: [confirmedID, stopped.id, unsafeRecord.id])
        precondition(targets.count == 1 && targets[confirmedID]?.item == item.itemIdentifier &&
            targets[confirmedID]?.confirmation == evidence)
        print("Verified issue identity, conflict-copy reveal, retry eligibility, recovery and retention, and six paginated pending-upload cases.")
    }
}
