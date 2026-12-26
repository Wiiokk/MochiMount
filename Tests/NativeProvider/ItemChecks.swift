import CryptoKit
import FileProvider
import Foundation

@main enum ItemChecks {
    static func main() throws {
        let account = "kcloud-item-test-" + UUID().uuidString
        let domain = NSFileProviderDomain(identifier: .init(account), displayName: "Fixture")
        let root = NSFileProviderItemIdentifier.rootContainer
        let target = URL(fileURLWithPath: "/fixture")
        func item(folder: Bool, version: Int, readOnly: Bool, id: NSFileProviderItemIdentifier, tag: String? = nil, pinned: Bool = false) throws -> ProviderItem {
            let remote = DAVEntry(url: target, name: "Fixture", isDirectory: folder, size: folder ? nil : 5,
                                  createdAt: nil, modifiedAt: Date(timeIntervalSince1970: TimeInterval(version)),
                                  etag: tag ?? "\"\(version)\"")
            return try ProviderItem(id: id, parent: root, entry: remote, domain: domain, readOnly: readOnly, cachedLocal: .init(), cachedPinned: pinned)
        }

        let folder = try item(folder: true, version: 1, readOnly: false, id: root)
        let changedFolder = try item(folder: true, version: 2, readOnly: false, id: root)
        let readOnlyFolder = try item(folder: true, version: 1, readOnly: true, id: root)
        precondition(folder.filename == "123云盘")
        precondition(folder.capabilities.contains(.allowsAddingSubItems) && folder.fileSystemFlags.contains(.userExecutable))
        precondition(!folder.capabilities.contains(.allowsDeleting))
        precondition(folder.itemVersion.contentVersion == changedFolder.itemVersion.contentVersion)
        precondition(folder.itemVersion.metadataVersion != changedFolder.itemVersion.metadataVersion)
        precondition(!readOnlyFolder.capabilities.contains(.allowsAddingSubItems) && !readOnlyFolder.fileSystemFlags.contains(.userWritable))
        precondition(readOnlyFolder.fileSystemFlags.contains(.userExecutable))
        precondition(folder.itemVersion.metadataVersion != readOnlyFolder.itemVersion.metadataVersion)

        let fileID = NSFileProviderItemIdentifier("fixture-file")
        let file = try item(folder: false, version: 1, readOnly: false, id: fileID)
        let changedFile = try item(folder: false, version: 2, readOnly: false, id: fileID)
        let weak = try item(folder: false, version: 1, readOnly: false, id: fileID, tag: "W/\"1\"")
        precondition(weak.itemVersion.contentVersion == file.itemVersion.contentVersion)
        precondition(!ProviderItem.isRetiredFolderVersion(changedFile.itemVersion.contentVersion, for: file.entry))
        precondition(changedFile.acceptsDeletion(base: file.itemVersion.contentVersion, creationReceipt: nil,
                                                matchingWrite: { $0 == changedFile.itemVersion.contentVersion }))
        precondition(!changedFile.acceptsDeletion(base: file.itemVersion.contentVersion, creationReceipt: nil,
                                                 matchingWrite: { _ in false }))
        let readOnlyFile = try item(folder: false, version: 1, readOnly: true, id: fileID)
        precondition(file.capabilities.contains(.allowsWriting) && !readOnlyFile.capabilities.contains(.allowsWriting))
        precondition(!readOnlyFile.capabilities.contains(.allowsDeleting))
        precondition(file.itemVersion.contentVersion != changedFile.itemVersion.contentVersion)
        let pinned = try item(folder: false, version: 1, readOnly: false, id: fileID, pinned: true)
        let subfolder = try item(folder: true, version: 1, readOnly: true, id: .init("folder"))
        precondition(file.capabilities.contains(.allowsEvicting) && readOnlyFile.capabilities.contains(.allowsEvicting))
        precondition(subfolder.capabilities.contains(.allowsEvicting))
        precondition(!folder.capabilities.contains(.allowsEvicting) && !pinned.capabilities.contains(.allowsEvicting))
        precondition(pinned.contentPolicy == .downloadEagerlyAndKeepDownloaded && file.contentPolicy == .inherited)
        precondition(file.itemVersion.metadataVersion != pinned.itemVersion.metadataVersion)

        let actionsURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("NativeProvider/Actions.plist")
        let actions = try PropertyListSerialization.propertyList(from: Data(contentsOf: actionsURL), format: nil) as! [[String:String]]
        let release = actions.first { $0["NSExtensionFileProviderActionIdentifier"] == "app.kcloudplus.release" }!
        let rule = NSPredicate(format: release["NSExtensionFileProviderActionActivationRule"]!, argumentArray: [])
        func candidate(_ item: ProviderItem, downloaded: Bool) -> [String:Any] {
            ["userInfo": item.userInfo!, "isDownloaded": downloaded]
        }
        func showsRelease(_ rows: [[String:Any]]) -> Bool { rule.evaluate(with: ["fileproviderItems": rows]) }
        precondition(showsRelease([candidate(file, downloaded: true), candidate(readOnlyFile, downloaded: true)]))
        precondition(showsRelease([candidate(subfolder, downloaded: false)]))
        precondition(!showsRelease([]) && !showsRelease([candidate(file, downloaded: false)]))
        precondition(!showsRelease([candidate(file, downloaded: true), candidate(pinned, downloaded: true)]))
        precondition(!showsRelease([candidate(folder, downloaded: true)]))
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try checkDirectoryLifetimes(domain: domain, scratch: scratch.appendingPathComponent("lifetimes"))
        let index = NativeProviderIndex(account: account, base: scratch)
        let endpoint = URL(string: "https://offline.invalid/dav/")!
        let entry = DAVEntry(url: endpoint.appendingPathComponent("saved"), name: "saved", isDirectory: false,
                             size: 5, createdAt: nil, modifiedAt: Date(timeIntervalSince1970: 1), etag: "etag")
        let node = try index.remember([entry], endpoint: endpoint)[0]
        let issued = Date(timeIntervalSince1970: 1_600_000_000)
        let token = try index.issuePinTicket([node.0], now: issued)
        let selected = try index.pinTicketItems(token, consume: false, now: issued)
        precondition(selected == [node.0])
        let consumed = try index.pinTicketItems(token, consume: true, now: issued)
        precondition(consumed == selected)
        precondition((try? index.pinTicketItems(token, consume: true, now: issued)) == nil)
        let expired = try index.issuePinTicket([node.0], now: issued)
        precondition((try? index.pinTicketItems(expired, consume: true, now: issued.addingTimeInterval(901))) == nil)
        precondition((try? index.issuePinTicket([.rootContainer], now: issued)) == nil)
        let original = try ProviderItem(id: node.0, parent: node.1, entry: entry, domain: domain, readOnly: true)
        var stamp = ProviderLocalMetadata()
        stamp.lastUsedDate = Date(timeIntervalSince1970: 333)
        // A fake input template carries additional fields. Only the date should be applied.
        stamp.tagData = Data([9])
        let template = try ProviderItem(id: node.0, parent: node.1, entry: entry, domain: domain,
                                       readOnly: false, cachedLocal: stamp, cachedPinned: true)
        let acknowledged = try ProviderLastUse.acknowledge(template, base: original.itemVersion, domain: domain,
                                                           index: index, readOnly: true)!
        precondition(acknowledged.lastUsedDate == stamp.lastUsedDate && acknowledged.tagData == nil)
        precondition(!acknowledged.pinned && !acknowledged.capabilities.contains(.allowsWriting))
        precondition(acknowledged.itemVersion.contentVersion == original.itemVersion.contentVersion)
        precondition(acknowledged.itemVersion.metadataVersion != original.itemVersion.metadataVersion)
        do {
            _ = try ProviderLastUse.acknowledge(template, base: original.itemVersion, domain: domain, index: index, readOnly: true)
            preconditionFailure("Strict metadata conflict was lost")
        } catch let error as NSError {
            precondition(error.domain == NSFileProviderErrorDomain && error.code == NSFileProviderError.cannotSynchronize.rawValue)
        }
        print("Native permissions, offline last-use acknowledgement, Finder eviction actions and version checks passed")
    }

    private static func checkDirectoryLifetimes(domain: NSFileProviderDomain, scratch: URL) throws {
        let endpoint = URL(string: "https://offline.invalid/dav/")!
        func openIndex() -> NativeProviderIndex {
            NativeProviderIndex(account: domain.identifier.rawValue, base: scratch)
        }
        func folder(_ name: String, _ stamp: Int) -> DAVEntry {
            DAVEntry(url: endpoint.appendingPathComponent(name), name: name, isDirectory: true, size: nil,
                     createdAt: nil, modifiedAt: Date(timeIntervalSince1970: TimeInterval(stamp)), etag: String(stamp))
        }
        func item(_ node: NativeProviderIndex.Node) throws -> ProviderItem {
            try ProviderItem(id: node.0, parent: node.1, entry: node.2, domain: domain, readOnly: false,
                             cachedLocal: .init(), cachedPinned: false)
        }
        let index = openIndex()
        let source = folder("saved", 1)
        let other = folder("other", 1)
        let original = try item(index.remember([source, other], endpoint: endpoint, completeDirectory: endpoint)[0])
        let id = original.itemIdentifier
        let legacy = original.itemVersion.contentVersion
        precondition(legacy == Data(SHA256.hash(data: Data("directory".utf8))))
        let legacyJSON = try JSONEncoder().encode(source)
        precondition(!String(decoding: legacyJSON, as: UTF8.self).contains("directoryGeneration"))

        // An empty folder can be missing from a poll and then reappear
        // with precisely its old timestamps, empty child set and ETag.
        _ = try index.remember([], endpoint: endpoint, completeDirectory: source.url)
        _ = try index.remember([other], endpoint: endpoint, completeDirectory: endpoint)
        let missing = try index.cachedEntry(for: id)
        precondition(missing == nil)
        let read = try index.beginWorkingRead(from: .init(Data()), context: "fixture")
        let anchor = try index.saveSnapshot([:], in: .workingSet)
        try index.finishWorkingRead(read, anchor: anchor)
        let reopened = openIndex()
        let restored = try item(reopened.remember([source], endpoint: endpoint)[0])
        let updated = restored.itemVersion.contentVersion
        precondition(restored.itemIdentifier == id && updated != legacy)
        precondition(ProviderItem.isRetiredFolderVersion(legacy, for: restored.entry))
        precondition(!ProviderItem.isRetiredFolderVersion(updated, for: restored.entry))
        let refusal = NSError.fileProviderErrorForRejectedDeletion(of: restored)
        precondition(refusal.domain == NSFileProviderErrorDomain && refusal.code == NSFileProviderError.deletionRejected.rawValue)
        precondition(restored.entry == source && Set([restored.entry, source]).count == 1)
        precondition(!restored.acceptsDeletion(base: legacy, creationReceipt: nil, matchingWrite: { _ in true }))
        precondition(!restored.acceptsDeletion(base: updated, creationReceipt: legacy, matchingWrite: { _ in true }))
        precondition(restored.acceptsDeletion(base: updated, creationReceipt: nil, matchingWrite: { _ in false }))
        precondition(restored.acceptsDeletion(base: Data(), creationReceipt: updated, matchingWrite: { _ in false }))

        let incremental = try index.beginWorkingRead(from: anchor, context: "fixture")
        let nodes = try index.changedNodes(incremental, endpoint: endpoint, previous: [:])
        precondition(nodes?.count == 1 && nodes?.first?.0 == id)
        let changed = try item(nodes![0])
        let full = try item(index.known(endpoint: endpoint).first { $0.0 == id }!)
        let page = try JSONEncoder().encode(ProviderPages.Row(full))
        let paged = try JSONDecoder().decode(ProviderPages.Row.self, from: page).item(in: domain)!
        precondition([changed, full, paged].allSatisfy { $0.itemVersion.contentVersion == updated })

        // Matching polls do not cause an extra journal entry. Child updates
        // and ordinary renames keep the existing generation, even after restart.
        try index.finishWorkingRead(incremental, anchor: anchor)
        let relisted = try item(openIndex().remember([source, other], endpoint: endpoint, completeDirectory: endpoint)[0])
        let unchanged = try index.beginWorkingRead(from: anchor, context: "fixture")
        precondition(unchanged.changed == [] && relisted.itemVersion.contentVersion == updated)
        let child = DAVEntry(url: source.url.appendingPathComponent("item"), name: "item", isDirectory: false,
                             size: 8, createdAt: nil, modifiedAt: nil, etag: nil)
        _ = try index.remember([child], endpoint: endpoint, completeDirectory: source.url)
        let refreshed = try item(index.remember([folder("saved", 2)], endpoint: endpoint)[0])
        precondition(refreshed.itemVersion.contentVersion == updated)
        let moved = folder("moved", 3)
        try index.relocate(id, to: moved.url, endpoint: endpoint)
        let renamed = try item(openIndex().remember([moved], endpoint: endpoint)[0])
        precondition(renamed.itemIdentifier == id && renamed.itemVersion.contentVersion == updated)
        _ = try index.remember([other], endpoint: endpoint, completeDirectory: endpoint)
        let again = try item(openIndex().remember([renamed.entry], endpoint: endpoint)[0])
        precondition(again.itemIdentifier == id && again.itemVersion.contentVersion != legacy)
        precondition(!again.acceptsDeletion(base: updated, creationReceipt: nil, matchingWrite: { _ in false }))
        let unaffected = try item(openIndex().remember([other], endpoint: endpoint)[0])
        precondition(unaffected.itemVersion.contentVersion == legacy)
        print("Revived folder identifiers, stale delete rejection, rename, journal, pages and restart verified")
    }
}
