import FileProvider
import Foundation

private final class FixtureItem: NSObject, NSFileProviderItem {
    let itemIdentifier = NSFileProviderItemIdentifier("synthetic-folder")
    let parentItemIdentifier = NSFileProviderItemIdentifier.rootContainer
    let filename = "Synthetic"
    var tagData: Data? {
        try? PropertyListSerialization.data(fromPropertyList: ["Test\n6"], format: .binary, options: 0)
    }
    let extendedAttributes = ["com.apple.icon.folder#S": Data("{\"sym\":\"person.crop.circle\"}".utf8)]
    let fileSystemFlags: NSFileProviderFileSystemFlags = [.userReadable, .userWritable, .hidden]
    let typeAndCreator = NSFileProviderTypeAndCreator(type: 1, creator: 2)
}

private final class Delivery: @unchecked Sendable {
    private let lock = NSLock()
    private var received = false
    func mark() { lock.withLock { received = true } }
    var isReceived: Bool { lock.withLock { received } }
}

@main enum MetadataChecks {
    static func main() throws {
        guard CommandLine.arguments.count == 3, let uuid = UUID(uuidString: CommandLine.arguments[2]) else { exit(64) }
        let domain = NSFileProviderDomain(identifier: .init("native-metadata-test-" + uuid.uuidString), displayName: "Test")
        let item = FixtureItem()
        let name = Notification.Name("test.kcloud.activity." + uuid.uuidString)
        let activity = ProviderActivity(notificationName: name)
        if CommandLine.arguments[1] == "watch" {
            let delivered = Delivery()
            let center = DistributedNotificationCenter.default()
            let observer = center.addObserver(forName: name, object: nil, queue: .main) { note in
                precondition(note.object == nil && note.userInfo?.isEmpty != false)
                delivered.mark()
            }
            defer { center.removeObserver(observer) }
            print("ready")
            fflush(stdout)
            let deadline = Date().addingTimeInterval(10)
            while !delivered.isReceived && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            precondition(delivered.isReceived, "The mock progress notification did not arrive.")
            let bytes = try Data(contentsOf: ProviderStorage.directory(domain).appendingPathComponent("activity.json"))
            let rows = try JSONSerialization.jsonObject(with: bytes) as! [[String: Any]]
            precondition(rows.first?["done"] as? Int == 123 && rows.first?["total"] as? Int == 456)
            print("Cross-process notification delivered after progress snapshot commit")
        } else if CommandLine.arguments[1] == "write" {
            try ProviderLocalMetadata.update(item, fields: [.tagData, .extendedAttributes, .fileSystemFlags, .typeAndCreator],
                                             domain: domain, identifier: item.itemIdentifier)
            activity.record(domain: domain, id: uuid, name: item.filename, done: 123, total: 456,
                                           message: "Synthetic recovery reference")
        } else {
            defer { if let dir = try? ProviderStorage.directory(domain) { try? FileManager.default.removeItem(at: dir) } }
            let value = try ProviderLocalMetadata.read(domain: domain, identifier: item.itemIdentifier)
            precondition(value.tagData == item.tagData && value.extendedAttributes == item.extendedAttributes)
            precondition(value.fileSystemFlags == item.fileSystemFlags && value.typeAndCreator?.creator == 2)
            let untouched = try ProviderLocalMetadata.read(domain: domain, identifier: .init("different-folder"))
            precondition(untouched.tagData == nil)
            let data = try activity.snapshot(domain)
            let rows = try JSONSerialization.jsonObject(with: data) as! [[String: Any]]
            precondition(rows.count == 1 && rows[0]["state"] as? String == "failed")
            precondition(rows[0]["done"] as? Int == 123 && (rows[0]["message"] as? String)?.contains("Synthetic recovery reference") == true)
            print("Finder tag, icon, flags and transfer recovery persisted across two processes")
        }
    }
}
