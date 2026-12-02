import Foundation

struct DropDestinations {
    static let limit = 3
    let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private func key(_ account: String) -> String { "MochiMount.DropFolders." + account }

    func favorites(for account: String) -> [[String]] {
        let saved = defaults.array(forKey: key(account)) as? [[String]] ?? []
        return Array(saved.filter { !$0.isEmpty && $0.allSatisfy(Self.validComponent) }.prefix(Self.limit))
    }

    func add(_ folder: URL, in root: URL, account: String) throws {
        let path = try Self.components(of: folder, in: root)
        guard !path.isEmpty else { throw CloudFailure("云盘根目录已经列在投递口中。") }
        var items = favorites(for: account)
        guard !items.contains(path) else { return }
        guard items.count < Self.limit else { throw CloudFailure("最多可添加三个常用目录，请先移除一个。") }
        items.append(path)
        defaults.set(items, forKey: key(account))
    }

    func remove(_ path: [String], account: String) {
        defaults.set(favorites(for: account).filter { $0 != path }, forKey: key(account))
    }

    /// Returns an active, account-bound grant. The caller balances the access after the
    /// preflight presenter has acquired its own scope on this exact bookmark URL.
    func openGrant(in root: URL, account: String) -> URL? {
        let bookmarkKey = key(account) + ".rootBookmark"
        guard let data = defaults.data(forKey: bookmarkKey) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI, .withoutMounting],
                                 relativeTo: nil, bookmarkDataIsStale: &stale),
              url.standardizedFileURL.path == root.standardizedFileURL.path,
              url.startAccessingSecurityScopedResource() else { return nil }
        if stale { try? saveGrant(url, account: account) }
        return url
    }

    func saveGrant(_ url: URL, account: String) throws {
        let data = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        defaults.set(data, forKey: key(account) + ".rootBookmark")
    }

    static func components(of folder: URL, in root: URL) throws -> [String] {
        guard folder.isFileURL, root.isFileURL else { throw CloudFailure("请选择访达中的云盘目录。") }
        let base = root.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let resolved = folder.resolvingSymlinksInPath().standardizedFileURL
        let candidate = resolved.pathComponents
        guard candidate.starts(with: base) else { throw CloudFailure("请选择当前「123云盘」内的文件夹。") }
        guard try resolved.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw CloudFailure("这个目录已不可用，请在访达确认位置后重新选择。")
        }
        return Array(candidate.dropFirst(base.count))
    }

    static func folder(_ path: [String], in root: URL) throws -> URL {
        guard path.allSatisfy(validComponent) else { throw CloudFailure("常用目录路径无效，请重新添加。") }
        let candidate = path.reduce(root) { $0.appendingPathComponent($1, isDirectory: true) }
        guard try components(of: candidate, in: root) == path else {
            throw CloudFailure("常用目录的位置已改变，请重新选择。")
        }
        return candidate
    }

    private static func validComponent(_ component: String) -> Bool {
        !component.isEmpty && component != "." && component != ".." && !component.contains("/") && !component.contains("\0")
    }
}
