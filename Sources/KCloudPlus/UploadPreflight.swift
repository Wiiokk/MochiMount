import Darwin
import Foundation

/// The directory descriptor binds publication to the reviewed directory. RENAME_EXCL
/// makes a destination created after review a collision instead of an overwrite.
final class DropDirectory {
    struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
    }
    let descriptor: Int32
    let identity: Identity

    init(root: URL, destination: URL) throws {
        let rootParts = root.standardizedFileURL.pathComponents
        let parts = destination.standardizedFileURL.pathComponents
        guard root.isFileURL, destination.isFileURL, parts.starts(with: rootParts) else {
            throw CloudFailure(tr("目标文件夹不在当前云盘位置。"))
        }
        var fd = open(root.standardizedFileURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw DropDirectory.systemError() }
        for name in parts.dropFirst(rootParts.count) {
            let next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let error = errno
            close(fd)
            guard next >= 0 else { throw DropDirectory.systemError(error) }
            fd = next
        }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            let error = DropDirectory.systemError()
            close(fd)
            throw error
        }
        descriptor = fd
        identity = Identity(device: info.st_dev, inode: info.st_ino)
    }

    deinit { close(descriptor) }

    static func systemError(_ code: Int32 = errno) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }
}

struct DropSourceStamp: Equatable, Codable, Sendable {
    let device: dev_t
    let inode: ino_t
    let mode: mode_t
    let bytes: Int64
    let modified: Int
    let modifiedNanos: Int
    let changed: Int
    let changedNanos: Int
    var isDirectory: Bool { (mode & S_IFMT) == S_IFDIR }
    var isFile: Bool { (mode & S_IFMT) == S_IFREG }

    init(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw DropDirectory.systemError() }
        self.init(info)
    }

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        mode = info.st_mode
        bytes = info.st_size
        modified = info.st_mtimespec.tv_sec
        modifiedNanos = info.st_mtimespec.tv_nsec
        changed = info.st_ctimespec.tv_sec
        changedNanos = info.st_ctimespec.tv_nsec
    }
}

struct DropFileIssue: Identifiable {
    var id: String { file.path }
    let file: URL
    let reason: String
    var nameOnly = false
}

struct DropReviewItem: Identifiable {
    let id = UUID()
    let source: URL
    var name: String
    var notice: String?
    var issues: [DropFileIssue] = []
    var additionalIssueCount = 0
    var fileCount = 0
    var bytes: Int64 = 0
    var ignoredCount = 0
    var emptyFileCount = 0
    var tempFiles = Set<String>()
    var omitTemporary = false
    var deepPaths = 0
    var suspectedDuplicates = 0
    var excludedFiles: Set<String> {
        guard omitTemporary else { return [] }
        return tempFiles
    }
    var warnings: [String] {
        var lines = [String]()
        if emptyFileCount > 0 { lines.append(tr("空文件 \(emptyFileCount)")) }
        if deepPaths > 0 { lines.append(tr("长路径 \(deepPaths)")) }
        if suspectedDuplicates > 0 { lines.append(tr("同名同大小 \(suspectedDuplicates)")) }
        if !tempFiles.isEmpty { lines.append((omitTemporary ? tr("跳过临时文件 ") : tr("疑似临时文件 ")) + String(tempFiles.count)) }
        return lines
    }
    var selected = true
    var existingFolderName: String?
    var existingFolderIdentity: DropDirectory.Identity?
    var update: FolderUpdate?
    var outputName: String { update?.root.name ?? name }
    var stamps: [String: DropSourceStamp] = [:]
    // Source-relative path -> new leaf name. Renames are applied only inside the private staging copy.
    var renames: [String: String] = [:]
    func mapped(_ path: String) -> String {
        var current = ""
        return path.split(separator: "/").map { part in
            current = current.isEmpty ? String(part) : current + "/" + part
            return renames[current] ?? String(part)
        }.joined(separator: "/")
    }
    var isDirectory: Bool { stamps[""]?.isDirectory == true }
    var canSelect: Bool { issues.isEmpty }
}

struct UploadPreflight {
    let destination: URL
    let domainRoot: URL
    let endpoint: URL
    fileprivate let directoryIdentity: DropDirectory.Identity
    let existingNames: Set<String>
    var items: [DropReviewItem]

    var plannedBytes: Int64 {
        var count: Int64 = 0
        for item in items where item.selected && item.canSelect {
            let omit = item.excludedFiles
            let paths = item.update?.selected.map(\.path) ?? item.stamps.keys.filter { !omit.contains($0) }
            for path in paths {
                guard let stamp = item.stamps[path], stamp.isFile else { continue }
                let sum = count.addingReportingOverflow(stamp.bytes)
                count = sum.overflow ? Int64.max : sum.partialValue
            }
        }
        return count
    }

    static func temporary(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower == ".ds_store" || lower.hasPrefix("~$") || lower.hasPrefix(".~lock.") ||
            lower.hasPrefix("._") || [".tmp", ".crdownload", ".download", ".part"].contains { lower.hasSuffix($0) }
    }

    static func nameKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased()
    }

    static func nameError(_ name: String, endpoint: URL) -> String? {
        do {
            guard name.utf8.count <= Int(NAME_MAX) else { throw CloudFailure(tr("名称超出本机文件系统限制。")) }
            _ = try DAVFiles.safeChildURL(endpoint: endpoint, directory: endpoint, name: name)
            return nil
        } catch { return error.localizedDescription }
    }

    func nameProblem(for item: DropReviewItem) -> String? {
        if let error = Self.nameError(item.outputName, endpoint: endpoint) { return error }
        let key = Self.nameKey(item.outputName)
        if item.update == nil && existingNames.contains(key) { return tr("目标已有同名项目，请改名或跳过。") }
        if items.contains(where: { $0.id != item.id && $0.selected && $0.canSelect && Self.nameKey($0.outputName) == key }) {
            return tr("另一个投递项目使用了相同名称。")
        }
        return nil
    }

    private static func numbered(_ name: String, taken: Set<String>, directory: Bool) -> String {
        let original = name as NSString
        let ext = directory ? "" : original.pathExtension
        let stem = ext.isEmpty ? name : original.deletingPathExtension
        let suffix = ext.isEmpty || ext.utf8.count > 128 ? "" : "." + ext
        var number = 1
        while true {
            let tail = (number == 1 ? "" : " (\(number))") + suffix
            var body = suffix.isEmpty ? name : stem
            while body.utf8.count + tail.utf8.count > Int(NAME_MAX), !body.isEmpty { body.removeLast() }
            let proposal = (body.isEmpty ? "未命名" : body) + tail
            if !taken.contains(nameKey(proposal)) { return proposal }
            number += 1
        }
    }

    private static func sanitized(_ name: String, endpoint: URL) -> String {
        var banned = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\"))
        if Pan123WebDAV.recognizes(endpoint) { banned.formUnion(CharacterSet(charactersIn: "\"*?|><:")) }
        let clean = name.components(separatedBy: banned).joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        return ["", ".", ".."].contains(clean) ? "未命名" : clean
    }

    /// Deterministic suggestions. Never rename the source, silently skip a child, or
    /// turn a repaired name into an overwrite of an existing directory.
    mutating func repairNames() {
        var taken = existingNames.union(items.filter { $0.update != nil }.map { Self.nameKey($0.outputName) })
        for i in items.indices where items[i].update == nil {
            var row = items[i]
            guard row.additionalIssueCount == 0, row.issues.allSatisfy(\.nameOnly), row.selected || !row.canSelect else { continue }
            var children: [String: Set<String>] = [:]
            for path in row.stamps.keys where !path.isEmpty {
                let leaf = (path as NSString).lastPathComponent
                children[(path as NSString).deletingLastPathComponent, default: []].insert(Self.nameKey(leaf))
            }
            for path in row.stamps.keys.sorted() where !path.isEmpty {
                let parent = (path as NSString).deletingLastPathComponent
                let leaf = (path as NSString).lastPathComponent
                guard Self.nameError(leaf, endpoint: endpoint) != nil else { continue }
                let candidate = Self.numbered(Self.sanitized(leaf, endpoint: endpoint),
                                              taken: children[parent] ?? [], directory: row.stamps[path]?.isDirectory == true)
                if leaf != candidate { row.renames[path] = candidate }
                children[parent, default: []].insert(Self.nameKey(candidate))
            }
            let name = Self.numbered(Self.sanitized(row.name, endpoint: endpoint), taken: taken, directory: row.isDirectory)
            if !row.renames.isEmpty {
                row.existingFolderName = nil
                row.existingFolderIdentity = nil
            }
            if name != row.name || !row.renames.isEmpty { row.notice = tr("已调整投递副本名称，原件保持不变。") }
            row.name = name
            row.issues = []
            row.selected = true
            taken.insert(Self.nameKey(name))
            items[i] = row
        }
    }

    static func inspect(sources: [URL], destination: URL, root: URL, endpoint: URL) async throws -> Self {
        let directory = try DropDirectory(root: root, destination: destination)
        let names = try FileManager.default.contentsOfDirectory(atPath: destination.path)
        let byName = Dictionary(grouping: names, by: nameKey)
        let existing = Set(byName.keys)
        var taken = existing
        let destPath = destination.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        var rows: [DropReviewItem] = []
        var seen = Set<String>()
        for source in sources {
            try Task.checkCancellation()
            guard seen.insert(source.standardizedFileURL.path).inserted else { continue }
            var row = DropReviewItem(source: source, name: source.lastPathComponent)
            let sourcePath = source.resolvingSymlinksInPath().standardizedFileURL.pathComponents
            if !source.isFileURL || destPath.starts(with: sourcePath) {
                row.issues.append(.init(file: source, reason: tr("请选取本机文件，目标不能位于所选文件夹内。")))
            } else {
                try snapshot(source, endpoint: endpoint, into: &row)
            }
            let key = nameKey(row.name)
            if row.isDirectory, let matches = byName[key], matches.count == 1,
               let existingName = matches.first,
               let folder = try? DropDirectory(root: root, destination: destination.appendingPathComponent(existingName)) {
                row.existingFolderName = existingName
                row.existingFolderIdentity = folder.identity
            }
            if taken.contains(key) {
                row.name = numbered(row.name, taken: taken, directory: row.isDirectory)
                row.notice = tr("同名项目将保留，已建议新名称。")
            }
            row.selected = row.canSelect
            if row.selected { taken.insert(nameKey(row.name)) }
            rows.append(row)
        }
        return Self(destination: destination, domainRoot: root, endpoint: endpoint,
                    directoryIdentity: directory.identity, existingNames: existing, items: rows)
    }

    static func snapshot(_ source: URL, endpoint: URL, into row: inout DropReviewItem,
                         excluding: ((String) -> Bool)? = nil) throws {
        var candidates = Set<String>()
        var pending: [(url: URL, relative: String)] = [(source, "")]
        while let (file, relative) = pending.popLast() {
            try Task.checkCancellation()
            do {
                if !relative.isEmpty, excluding?(relative) == true {
                    row.ignoredCount += 1
                    continue
                }
                let stamp = try DropSourceStamp(file)
                row.stamps[relative] = stamp
                guard stamp.isFile || stamp.isDirectory else {
                    throw CloudFailure(tr("符号链接或特殊文件，请先在访达打包。"))
                }
                if stamp.isFile {
                    row.fileCount += 1
                    let sum = row.bytes.addingReportingOverflow(stamp.bytes)
                    row.bytes = sum.overflow ? Int64.max : sum.partialValue
                    if stamp.bytes == 0 { row.emptyFileCount += 1 }
                    if temporary(file.lastPathComponent) { row.tempFiles.insert(relative) }
                    if !candidates.insert(nameKey(file.lastPathComponent) + "/" + String(stamp.bytes)).inserted { row.suspectedDuplicates += 1 }
                }
                if relative.utf8.count > 800 { row.deepPaths += 1 }
                if !relative.isEmpty, let problem = nameError(file.lastPathComponent, endpoint: endpoint) {
                    if row.issues.count < 100 { row.issues.append(.init(file: file, reason: problem, nameOnly: true)) }
                    else { row.additionalIssueCount += 1 }
                }
                guard access(file.path, stamp.isDirectory ? R_OK | X_OK : R_OK) == 0 else {
                    throw DropDirectory.systemError()
                }
                let fork = getxattr(file.path, "com.apple.ResourceFork", nil, 0, 0, XATTR_NOFOLLOW)
                if fork > 0 { throw CloudFailure(tr("含资源分支，建议先在访达打包。")) }
                if fork < 0 && errno != ENOATTR && errno != ENOTSUP { throw DropDirectory.systemError() }
                if stamp.isDirectory {
                    let names = try FileManager.default.contentsOfDirectory(atPath: file.path)
                    if Set(names.map(nameKey)).count != names.count {
                        throw CloudFailure(tr("文件夹中存在仅大小写或字符组合不同的同名项，请先整理。"))
                    }
                    for name in names {
                        pending.append((file.appendingPathComponent(name), relative.isEmpty ? name : relative + "/" + name))
                    }
                }
            } catch {
                if row.issues.count < 100 {
                    row.issues.append(.init(file: file, reason: error.localizedDescription))
                } else { row.additionalIssueCount += 1 }
            }
        }
    }

    func validateDestination(forUpdate row: DropReviewItem) throws {
        try validateDestination()
        guard let name = row.existingFolderName, let expected = row.existingFolderIdentity,
              try DropDirectory(root: domainRoot, destination: destination.appendingPathComponent(name)).identity == expected else {
            throw CloudFailure(tr("要更新的文件夹已移动或更换，请重新投递。"))
        }
    }

    private func validateDestination() throws {
        guard try DropDirectory(root: domainRoot, destination: destination).identity == directoryIdentity else {
            throw CloudFailure(tr("目标文件夹已移动或更换，请重新选择。"))
        }
    }

    /// Prepare the whole top-level item outside the provider before a single atomic publication.
    /// Re-check both trees to catch additions, removals and symlink swaps since review.
    func deliver(_ item: DropReviewItem, validate: @escaping @MainActor () async throws -> Void) async throws -> URL {
        try Task.checkCancellation()
        guard item.update == nil, item.canSelect, let approved = items.first(where: { $0.id == item.id }), approved.selected,
              approved.name == item.name, approved.source == item.source, approved.stamps == item.stamps,
              approved.renames == item.renames, approved.excludedFiles == item.excludedFiles, nameProblem(for: approved) == nil else { throw CloudFailure(tr("请重新检查投递项目和目标名称。")) }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("MochiMount-Drop-" + UUID().uuidString, isDirectory: true)
        guard !temp.resolvingSymlinksInPath().standardizedFileURL.pathComponents.starts(with:
                item.source.resolvingSymlinksInPath().standardizedFileURL.pathComponents) else {
            throw CloudFailure(tr("该文件夹包含暂存位置，请选择其中的文件或子文件夹。"))
        }
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: temp) }
        let staged = temp.appendingPathComponent("payload")
        let changed = CloudFailure(tr("源文件在检查后发生变化，请重新投递。"))
        var current = DropReviewItem(source: item.source, name: item.name)
        try Self.snapshot(item.source, endpoint: endpoint, into: &current)
        func matches(_ row: DropReviewItem) -> Bool {
            row.additionalIssueCount == 0 && row.stamps == item.stamps &&
                (row.canSelect || (!item.renames.isEmpty && row.issues.allSatisfy(\.nameOnly)))
        }
        guard matches(current) else { throw changed }

        // copyItem preserves file metadata and uses a fast clone on supporting volumes.
        try FileManager.default.copyItem(at: item.source, to: staged)
        try Task.checkCancellation()
        var copied = DropReviewItem(source: staged, name: item.name)
        try Self.snapshot(staged, endpoint: endpoint, into: &copied)
        if !item.renames.isEmpty {
            guard copied.additionalIssueCount == 0, copied.issues.allSatisfy(\.nameOnly),
                  copied.stamps.keys == item.stamps.keys else { throw changed }
            for path in item.renames.keys.sorted(by: { $0.utf8.count > $1.utf8.count }) {
                guard let name = item.renames[path], copied.stamps[path] != nil,
                      Self.nameError(name, endpoint: endpoint) == nil else { throw changed }
                let file = staged.appendingPathComponent(path)
                let dir = try DropDirectory(root: staged, destination: file.deletingLastPathComponent())
                guard renameatx_np(dir.descriptor, file.lastPathComponent, dir.descriptor, name, UInt32(RENAME_EXCL)) == 0 else {
                    throw DropDirectory.systemError()
                }
            }
            copied = DropReviewItem(source: staged, name: item.name)
            try Self.snapshot(staged, endpoint: endpoint, into: &copied)
        }
        guard copied.canSelect, copied.stamps.count == item.stamps.count, item.stamps.allSatisfy({ path, expected in
            guard let actual = copied.stamps[item.mapped(path)] else { return false }
            return actual.isDirectory == expected.isDirectory && (expected.isDirectory || actual.bytes == expected.bytes)
        }) else { throw changed }
        for path in item.excludedFiles {
            guard !path.isEmpty, item.stamps[path]?.isFile == true, Self.temporary((path as NSString).lastPathComponent) else { throw changed }
            let target = staged.appendingPathComponent(item.mapped(path))
            let parent = try DropDirectory(root: staged, destination: target.deletingLastPathComponent())
            guard unlinkat(parent.descriptor, target.lastPathComponent, 0) == 0 else { throw DropDirectory.systemError() }
        }
        try await validate()
        try Task.checkCancellation()
        current = DropReviewItem(source: item.source, name: item.name)
        try Self.snapshot(item.source, endpoint: endpoint, into: &current)
        guard matches(current) else { throw changed }
        try Task.checkCancellation()

        let directory = try DropDirectory(root: domainRoot, destination: destination)
        guard directory.identity == directoryIdentity else { throw CloudFailure(tr("目标文件夹已移动或更换，请重新选择。")) }
        let result = renameatx_np(AT_FDCWD, staged.path, directory.descriptor, item.name, UInt32(RENAME_EXCL))
        if result != 0 {
            let code = errno
            if code == EEXIST || code == ENOTEMPTY { throw CloudFailure(tr("投递期间出现同名项目。请重新投递并改名。")) }
            if code == EXDEV { throw CloudFailure(tr("目标与暂存目录位于不同宗卷，无法一次提交；请使用访达拷贝。")) }
            throw DropDirectory.systemError(code)
        }
        return destination.appendingPathComponent(item.name)
    }
}
