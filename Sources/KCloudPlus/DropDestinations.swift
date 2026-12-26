import Foundation

struct DropDestinations {
    let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private func key(_ account: String) -> String { "MochiMount.DropFolders." + account }

    func favorites(for account: String) -> [[String]] {
        let saved = defaults.array(forKey: key(account)) as? [[String]] ?? []
        return saved.filter { !$0.isEmpty && $0.allSatisfy(Self.validComponent) && !BrowserSafety.possibleVault($0) }
    }

    func replaceFavorites(_ folders: [[String]], account: String) throws {
        guard !account.isEmpty, folders.allSatisfy({ !$0.isEmpty && $0.allSatisfy(Self.validComponent) && !BrowserSafety.possibleVault($0) }) else {
            throw CloudFailure(tr("常用目录包含无效或保留路径，未修改。"))
        }
        var seen = Set<[String]>()
        defaults.set(folders.filter { seen.insert($0).inserted }, forKey: key(account))
    }

    func add(_ folder: URL, in root: URL, account: String) throws {
        let path = try Self.components(of: folder, in: root)
        guard !path.isEmpty else { throw CloudFailure(tr("云盘根目录已在上传位置列表中。")) }
        var items = favorites(for: account)
        guard !items.contains(path) else { return }
        items.append(path)
        try replaceFavorites(items, account: account)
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
        guard folder.isFileURL, root.isFileURL else { throw CloudFailure(tr("请选择访达中的云盘目录。")) }
        let base = root.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let resolved = folder.resolvingSymlinksInPath().standardizedFileURL
        let candidate = resolved.pathComponents
        guard candidate.starts(with: base) else { throw CloudFailure(tr("请选择当前「123云盘」内的文件夹。")) }
        guard try resolved.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw CloudFailure(tr("这个目录已不可用，请在访达确认位置后重新选择。"))
        }
        return Array(candidate.dropFirst(base.count))
    }

    static func folder(_ path: [String], in root: URL) throws -> URL {
        guard path.allSatisfy(validComponent) else { throw CloudFailure(tr("常用目录路径无效，请重新添加。")) }
        let candidate = path.reduce(root) { $0.appendingPathComponent($1, isDirectory: true) }
        guard try components(of: candidate, in: root) == path else {
            throw CloudFailure(tr("常用目录的位置已改变，请重新选择。"))
        }
        return candidate
    }

    static func validComponent(_ component: String) -> Bool {
        !component.isEmpty && component != "." && component != ".." && !component.contains("/") && !component.contains("\0")
    }
}
