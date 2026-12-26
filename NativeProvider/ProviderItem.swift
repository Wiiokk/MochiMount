import CryptoKit
import FileProvider
import UniformTypeIdentifiers

final class ProviderItem: NSObject, NSFileProviderItem {
    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let entry: DAVEntry
    let account: String
    let readOnly: Bool
    let local: ProviderLocalMetadata
    let pinned: Bool
    let permanent: Bool
    let keepUntil: Date?
    let contentPolicy: NSFileProviderContentPolicy
    init(id: NSFileProviderItemIdentifier, parent: NSFileProviderItemIdentifier, entry: DAVEntry,
         domain: NSFileProviderDomain, readOnly: Bool, cachedLocal: ProviderLocalMetadata? = nil, cachedPinned: Bool? = nil) throws {
        itemIdentifier = id
        parentItemIdentifier = parent
        self.entry = entry
        self.account = domain.identifier.rawValue
        self.readOnly = readOnly
        local = try cachedLocal ?? ProviderLocalMetadata.read(domain:domain,identifier:id)
        let retention = NativeRetentionStore(account:domain.identifier.rawValue)
        let settings = cachedPinned == false ? (permanent: false, until: nil as Date?) : retention.pinSettings(id)
        permanent = settings.permanent
        keepUntil = settings.until
        pinned = cachedPinned ?? (settings.permanent || settings.until != nil)
        contentPolicy = pinned ? .downloadEagerlyAndKeepDownloaded : (id == .rootContainer ? .downloadLazily : .inherited)
    }
    var filename: String { itemIdentifier == .rootContainer ? "123云盘" : entry.name }
    var contentType: UTType { entry.isDirectory ? .folder : (UTType(filenameExtension:(filename as NSString).pathExtension) ?? .data) }
    var capabilities: NSFileProviderItemCapabilities {
        var c: NSFileProviderItemCapabilities = entry.isDirectory ? [.allowsContentEnumerating] : [.allowsReading]
        // Some Finder eviction paths still check the capability in addition to contentPolicy.
        // Releasing local bytes is independent of the account's permission to edit the cloud.
        if itemIdentifier != .rootContainer && !pinned { c.insert(.allowsEvicting) }
        if !readOnly {
            if entry.isDirectory { c.insert(.allowsAddingSubItems) } else { c.insert(.allowsWriting) }
            if itemIdentifier != .rootContainer { c.formUnion([.allowsDeleting,.allowsRenaming,.allowsReparenting]) }
        }
        return c
    }
    var documentSize: NSNumber? { entry.size.map(NSNumber.init(value:)) }
    var creationDate: Date? { local.creationDate ?? entry.createdAt }
    var contentModificationDate: Date? { local.contentModificationDate ?? entry.modifiedAt }
    var lastUsedDate: Date? {local.lastUsedDate}
    var extendedAttributes: [String:Data] {local.extendedAttributes}
    var tagData: Data? {local.tagData}
    var fileSystemFlags: NSFileProviderFileSystemFlags {
        var flags = local.fileSystemFlags ?? [.userReadable, .userWritable]
        if readOnly { flags.remove(.userWritable) }
        if entry.isDirectory { flags.insert(.userExecutable) }
        return flags
    }
    var typeAndCreator: NSFileProviderTypeAndCreator {local.typeAndCreator ?? NSFileProviderTypeAndCreator(type:0,creator:0)}
    var userInfo: [AnyHashable:Any]? {
        ["kcloudPinned": pinned, "kcloudPermanent": permanent, "kcloudTimed": keepUntil != nil, "kcloudCanRelease": itemIdentifier != .rootContainer && !pinned,
         "kcloudFolder": entry.isDirectory, "kcloudBandizipWritable": itemIdentifier != .rootContainer && !readOnly]
    }
    static func contentVersion(for entry: DAVEntry) -> Data {
        // A directory has its own child enumerator. Changes to the children must not invalidate
        // a rename or empty-directory removal. Only a new lifetime at the same
        // path changes this stamp. Keep the legacy value until then.
        if entry.isDirectory {
            let stamp = entry.directoryGeneration.map { "directory/" + $0.uuidString } ?? "directory"
            return Data(SHA256.hash(data: Data(stamp.utf8)))
        }
        let ts = entry.modifiedAt.map { String($0.timeIntervalSince1970) } ?? ""
        var tag = entry.etag ?? ""
        if entry.size != nil, entry.modifiedAt != nil, tag.hasPrefix("W/\"") {
            // Some DAV servers promote the same tag from weak to strong after the first second.
            // This representation is for Finder only. HTTP preconditions still use the original tag.
            tag = String(tag.dropFirst(2))
        }
        let contentStamp = [tag, ts, entry.size.map(String.init) ?? ""].joined(separator: "|")
        return Data(SHA256.hash(data: Data(contentStamp.utf8)))
    }

    /// A write racing the deletion can only vouch for its own lifetime.
    /// A new write on a revived folder cannot authorize an older Finder delete.
    static func isRetiredFolderVersion(_ version: Data, for entry: DAVEntry) -> Bool {
        entry.isDirectory && entry.directoryGeneration != nil && version != contentVersion(for: entry)
    }

    func acceptsDeletion(base: Data, creationReceipt: Data?, matchingWrite: (Data) -> Bool) -> Bool {
        let current = Self.contentVersion(for: entry)
        if let creationReceipt { return creationReceipt == current }
        if base == current { return true }
        if Self.isRetiredFolderVersion(base, for: entry) { return false }
        return matchingWrite(current)
    }
    var itemVersion: NSFileProviderItemVersion {
        let ts = entry.modifiedAt.map { String($0.timeIntervalSince1970) } ?? ""
        var meta = Data([filename,parentItemIdentifier.rawValue,String(capabilities.rawValue),String(contentPolicy.rawValue),String(pinned)].joined(separator:"|").utf8)
        if let keepUntil { meta.append(Data(String(keepUntil.timeIntervalSince1970).utf8)) }
        if permanent { meta.append(Data("permanent".utf8)) }
        if entry.isDirectory { meta.append(Data(ts.utf8)) }
        meta.append(local.digest)
        return NSFileProviderItemVersion(contentVersion:Self.contentVersion(for: entry),metadataVersion:Data(SHA256.hash(data:meta)))
    }
}
