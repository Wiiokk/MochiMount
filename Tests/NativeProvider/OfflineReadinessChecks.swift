import FileProvider
import Foundation

@main enum OfflineReadinessChecks {
    static func main() async throws {
        let endpoint = URL(string: "https://dav.test/folder")!
        func node(_ name: String, bytes: Int64? = nil, folder: Bool = false) -> OfflineTree.Node {
            let id = NSFileProviderItemIdentifier(name)
            let entry = DAVEntry(url: endpoint.appendingPathComponent(name), name: name, isDirectory: folder, size: bytes,
                                 createdAt: nil, modifiedAt: nil, etag: nil)
            return .init(id: id, nearestID: id, entry: entry, relative: name)
        }
        let root = node("docs", folder: true), nested = node("sub", folder: true), broken = node("denied", folder: true)
        let first = node("one", bytes: 100), second = node("two", bytes: 200), unknown = node("unknown")
        let initial = FinderOfflineFolder(id: "docs", name: "docs")
        var listed = Set<String>()
        var graph = ["docs": [first, nested, broken], "sub": [second, unknown]]
        var inaccessible = true
        func inspect() async throws -> FinderOfflineFolder {
            var result = try await OfflineTree.walk(root, folder: initial, children: { folder in
                listed.insert(folder.entry.name)
                if inaccessible && folder.entry.name == "denied" { throw CocoaError(.fileReadNoPermission) }
                return graph[folder.entry.name] ?? []
            }, observation: { file in
                if inaccessible && file.entry.name == "two" { return ("下载失败", true, true) }
                if file.entry.name == "unknown" { return ("等待下载", true, false) }
                return nil
            }, publish: { partial in precondition(!partial.finished && !partial.isReady) })
            result.finished = true
            return result
        }
        let firstPass = try await inspect()
        precondition(listed == ["docs", "sub", "denied"] && firstPass.unreadDirectories == 1 && !firstPass.isReady)
        precondition(firstPass.files == 3 && firstPass.ready == 1 && firstPass.readyBytes == 100 && firstPass.remainingBytes == 200)
        precondition(firstPass.unknownSizes == 1 && firstPass.details.contains { $0.target == "two" && $0.canRetry && $0.isProblem })
        graph["sub"] = [second]
        inaccessible = false
        let refreshed = try await inspect()
        precondition(refreshed.files == 2 && refreshed.ready == 2 && refreshed.readyBytes == 300 && refreshed.remainingBytes == 0 && refreshed.isReady)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let newUpload = scratch.appendingPathComponent("local-upload")
        try Data(repeating: 0xa5, count: 100).write(to: newUpload)
        let uploaded = try await OfflineTree.onDisk(first, id: first.nearestID) { _ in newUpload }
        let samePathDifferentSize = try await OfflineTree.onDisk(second, id: second.nearestID) { _ in newUpload }
        let directory = try await OfflineTree.onDisk(root, id: root.nearestID) { _ in scratch }
        let missing = try await OfflineTree.onDisk(first, id: first.nearestID) { _ in scratch.appendingPathComponent("missing") }
        let symlink = scratch.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: newUpload)
        let linked = try await OfflineTree.onDisk(first, id: first.nearestID) { _ in symlink }
        precondition(uploaded && directory && !samePathDifferentSize && !missing && !linked)
        let index = NativeProviderIndex(account: "test", base: scratch)
        let ids = try index.remember([root.entry], endpoint: endpoint)
        let known = try index.offlineChildIDs(in: root.entry.url, parent: ids[0].0, endpoint: endpoint)
        precondition(known.isEmpty)
        let all = try index.known(endpoint: endpoint)
        precondition(all.count == 1)
        let file = DAVEntry(url: root.entry.url.appendingPathComponent("晚到 #1"), name: "晚到 #1",
                            isDirectory: false, size: 12, createdAt: nil, modifiedAt: nil, etag: nil)
        let before = try index.offlineIDs(root: ids[0].0, relative: [file.name])
        precondition(before.isEmpty)
        let child = try index.remember([file], endpoint: endpoint)
        let late = try index.offlineIDs(root: ids[0].0, relative: [file.name, "../晚到 #1", "missing"])
        precondition(late.count == 1 && late[file.name] == child.first?.0)
        _ = try index.remember([], endpoint: endpoint, completeDirectory: root.entry.url)
        let vanished = try index.offlineIDs(root: ids[0].0, relative: [file.name])
        precondition(vanished.isEmpty)
        print("Finder 离线状态：嵌套枚举、不可读目录、未知大小、下载失败、云端变化及检查不写入工作集通过")
    }
}
