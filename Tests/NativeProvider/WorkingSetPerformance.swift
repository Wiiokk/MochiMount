import FileProvider
import Foundation

/// Timings isolate the local index. DAV I/O and the retention scan are excluded.
@main enum WorkingSetPerformance {
    static func main() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let endpoint = URL(string: "https://dav.invalid/allowed")!
        let index = NativeProviderIndex(account: "synthetic", base: base)
        let domain = NSFileProviderDomain(identifier: .init("synthetic"), displayName: "Test")
        func entry(_ url: URL, folder: Bool, tag: String = "a") -> DAVEntry {
            DAVEntry(url: url, name: url.lastPathComponent, isDirectory: folder, size: folder ? nil : 123456,
                     createdAt: Date(timeIntervalSince1970: 100), modifiedAt: Date(timeIntervalSince1970: 200), etag: "\"\(tag)\"")
        }
        func now() -> Double { ProcessInfo.processInfo.systemUptime }

        let t0 = now()
        var directory = endpoint
        for i in 0..<6 {
            directory = directory.appendingPathComponent("演示项目 + \(i) \(i % 2 == 0 ? "中文" : "ENG")")
            _ = try index.remember([entry(directory, folder: true)], endpoint: endpoint)
        }
        let folders = (0..<100).map { entry(directory.appendingPathComponent("dir-\($0)"), folder: true) }
        let ids = try index.remember(folders, endpoint: endpoint, completeDirectory: directory)
        for folder in folders {
            let files = (0..<1000).map { entry(folder.url.appendingPathComponent("项目-样本 \($0) + image.png"), folder: false) }
            _ = try index.remember(files, endpoint: endpoint, completeDirectory: folder.url)
        }
        print("100106 entries generated", now() - t0)
        let baseline = try index.beginWorkingRead(from: NSFileProviderSyncAnchor(Data()), context: "same")
        let t = now()
        var versions = [String: String]()
        var nodeCount = 0
        func compute() throws {
            let all = try index.known(endpoint: endpoint)
            nodeCount = all.count
            for (id, parent, e) in all {
                let item = try ProviderItem(id: id, parent: parent, entry: e, domain: domain, readOnly: false,
                                            cachedLocal: ProviderLocalMetadata(), cachedPinned: false)
                let v = item.itemVersion
                versions[id.rawValue] = (v.contentVersion + v.metadataVersion).base64EncodedString()
            }
        }
        try compute()
        precondition(nodeCount == 100106 && ids.count == 100)
        let a = try index.saveSnapshot(versions, in: .workingSet)
        let previous = try index.snapshot(a, in: .workingSet)
        precondition(previous == versions)
        let full = now() - t
        print("Full local version check in seconds", full)
        try index.finishWorkingRead(baseline, anchor: a)
        let t1 = now()
        let repeats = 50
        for _ in 0..<repeats {
            let check = try index.beginWorkingRead(from: a, context:"same")
            precondition(check.changed?.isEmpty == true)
        }
        let fast = (now() - t1) / Double(repeats)
        print("Unchanged index check, mean seconds", fast)
        let t2 = now()
        let updated = entry(folders[55].url.appendingPathComponent("项目-样本 3 + image.png"), folder: false, tag:"changed")
        let result = try index.remember([updated], endpoint: endpoint)
        let read = try index.beginWorkingRead(from: a, context:"same")
        precondition(read.changed == [result[0].0.rawValue])
        let slice = try index.changedNodes(read, endpoint: endpoint, previous: previous)
        precondition(slice?.count == 1 && slice?[0].2.etag == updated.etag)
        print("Update and select one row in seconds", now() - t2)
        precondition(fast < full / 10)
    }
}
