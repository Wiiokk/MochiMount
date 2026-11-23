import FileProvider
import Foundation

@main enum ItemChecks {
    static func main() throws {
        let account = "kcloud-item-test-" + UUID().uuidString
        let domain = NSFileProviderDomain(identifier: .init(account), displayName: "Fixture")
        let root = NSFileProviderItemIdentifier.rootContainer
        let target = URL(fileURLWithPath: "/fixture")
        func item(folder: Bool, version: Int, readOnly: Bool, id: NSFileProviderItemIdentifier, tag: String? = nil) throws -> ProviderItem {
            let remote = DAVEntry(url: target, name: "Fixture", isDirectory: folder, size: folder ? nil : 5,
                                  createdAt: nil, modifiedAt: Date(timeIntervalSince1970: TimeInterval(version)),
                                  etag: tag ?? "\"\(version)\"")
            return try ProviderItem(id: id, parent: root, entry: remote, domain: domain, readOnly: readOnly)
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
        let readOnlyFile = try item(folder: false, version: 1, readOnly: true, id: fileID)
        precondition(file.capabilities.contains(.allowsWriting) && !readOnlyFile.capabilities.contains(.allowsWriting))
        precondition(!readOnlyFile.capabilities.contains(.allowsDeleting))
        precondition(file.itemVersion.contentVersion != changedFile.itemVersion.contentVersion)
        print("Native root permissions, directory versions and same-size file updates passed")
    }
}
