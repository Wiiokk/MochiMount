import Darwin
import Foundation

/// A one-way delivery into an existing WebDAV collection. Directory listings carry
/// no content proof; a file is marked identical only after an explicit byte comparison.
struct FolderUpdate {
    enum Kind: String, CaseIterable {
        case added = "新增", changed = "已变化", identical = "相同", uncertain = "待核对", cloudOnly = "仅云端"
    }

    struct Entry: Identifiable {
        let path: String
        let directory: Bool
        let remote: DAVEntry?
        var kind: Kind
        var explanation: String
        var selected = false
        var localProof: UploadFingerprint?
        var remoteProof: UploadFingerprint?
        var id: String { path }
        var canVerify: Bool {
            remote?.isDirectory == false && !directory && (kind == .uncertain || kind == .changed) && comparable
        }
        var comparable = false
        var canSelect: Bool {
            kind == .added || (kind == .changed && remoteProof != nil && localProof != nil
                && remote.map { ProviderDAVWrites.sameVersion($0, $0) } == true)
        }
    }

    enum Completion {
        case directory(String)
        case file(String, DAVEntry, UploadFingerprint)
    }

    let root: DAVEntry
    var entries: [Entry]
    private let missingDirectories: Set<String>
    var selected: [Entry] { entries.filter { $0.selected && $0.canSelect } }

    static func compare(_ row: DropReviewItem, root: DAVEntry,
                        list: (URL) async throws -> [DAVEntry]) async throws -> Self {
        guard row.canSelect, row.isDirectory, root.isDirectory, root.name == row.existingFolderName else {
            throw CloudFailure(tr("已有文件夹已移动或更名，请重新投递。"))
        }
        let children = Dictionary(grouping: row.stamps.keys.filter { !$0.isEmpty }) { ($0 as NSString).deletingLastPathComponent }
        var pending: [(String, DAVEntry?)] = [("", root)]
        var entries: [Entry] = []
        var missing = Set<String>()
        while let (parent, folder) = pending.popLast() {
            try Task.checkCancellation()
            var byName: [String: [DAVEntry]] = [:]
            if let folder { byName = Dictionary(grouping: try await list(folder.url)) { UploadPreflight.nameKey($0.name) } }
            for path in children[parent] ?? [] {
                guard let stamp = row.stamps[path] else { continue }
                let name = (path as NSString).lastPathComponent
                let matches = byName.removeValue(forKey: UploadPreflight.nameKey(name)) ?? []
                guard let remote = matches.first else {
                    if stamp.isDirectory {
                        missing.insert(path)
                        if !(children[path] ?? []).isEmpty { pending.append((path, nil)); continue }
                    }
                    entries.append(Entry(path: path, directory: stamp.isDirectory, remote: nil, kind: .added,
                                         explanation: stamp.isDirectory ? tr("创建空文件夹") : tr("上传新文件"), selected: true))
                    continue
                }
                if matches.count != 1 || remote.name != name || stamp.isDirectory != remote.isDirectory {
                    entries.append(Entry(path: path, directory: stamp.isDirectory, remote: remote, kind: .uncertain,
                                         explanation: tr("名称或类型冲突，保留已有项目")))
                } else if stamp.isDirectory {
                    pending.append((path, remote))
                } else {
                    let different = remote.size.map { $0 != stamp.bytes } == true
                    entries.append(Entry(path: path, directory: false, remote: remote, kind: different ? .changed : .uncertain,
                                         explanation: different ? tr("文件大小不同") : tr("尚未核对文件内容"), comparable: true))
                }
            }
            for remote in byName.values.flatMap({ $0 }) {
                entries.append(Entry(path: parent.isEmpty ? remote.name : parent + "/" + remote.name,
                                     directory: remote.isDirectory, remote: remote, kind: .cloudOnly,
                                     explanation: remote.isDirectory ? tr("保留整个云端文件夹") : tr("保留云端文件")))
            }
        }
        return Self(root: root, entries: entries.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending },
                    missingDirectories: missing)
    }

    func verify(_ entry: Entry, source: DropReviewItem, credentials: DAVAccessCredentials) async throws -> Entry {
        guard entry.canVerify, let remote = entry.remote,
              let current = try await DAVFiles.metadata(at: remote.url, credentials: credentials),
              current.isDirectory == remote.isDirectory, current.size == remote.size,
              current.modifiedAt == remote.modifiedAt, current.etag == remote.etag else { throw DAVFileError.stale }
        let localProof = try source.readFile(entry.path) { try ManagedUpload.fingerprint($0) }
        let remoteProof = try await ManagedUpload.readback(current, credentials: credentials)
        _ = try source.checkedURL(entry.path)
        var result = entry
        result.selected = false
        result.localProof = localProof
        result.remoteProof = remoteProof
        result.kind = localProof == remoteProof ? .identical : .changed
        result.explanation = result.kind == .identical ? tr("SHA-256 一致，将跳过") :
            (result.canSelect ? tr("SHA-256 不同，可勾选替换") : tr("内容不同，服务器缺少安全替换所需的版本信息"))
        return result
    }

    /// Creates only the missing ancestors of selected leaves. An intervening MKCOL
    /// by another client is a collision. Existing cloud-only branches are never visited.
    func deliver(source: DropReviewItem, credentials c: DAVAccessCredentials, rules: FinderTrashSnapshot? = nil,
                 validate: @escaping @Sendable () async throws -> Void,
                 announce: @MainActor (String) -> Void,
                 completed: @MainActor (Completion) async -> Void,
                 report: @escaping @MainActor @Sendable (String) -> Void) async throws {
        let authorize: @Sendable () async throws -> Void = {
            try Task.checkCancellation()
            try await validate()
            try Task.checkCancellation()
        }
        var created = Set<String>()
        for entry in selected {
            try await authorize()
            await announce(entry.path)
            do {
                let file = try source.checkedURL(entry.path)
                var directory = root.url
                var prefix = ""
                for part in entry.path.split(separator: "/").dropLast().map(String.init) {
                    prefix = prefix.isEmpty ? part : prefix + "/" + part
                    let child = try DAVFiles.safeChildURL(endpoint: c.endpoint, directory: directory, name: part)
                    if missingDirectories.contains(prefix) && !created.contains(prefix) {
                        try await authorize()
                        _ = try source.checkedURL(entry.path)
                        try await DAVFiles.createFolder(endpoint: c.endpoint, username: c.username, password: c.password,
                                                        directory: directory, name: part)
                        created.insert(prefix)
                        await completed(.directory(prefix))
                    }
                    directory = child
                }
                let name = file.lastPathComponent
                let target = try DAVFiles.safeChildURL(endpoint: c.endpoint, directory: directory, name: name)
                if entry.directory {
                    guard entry.kind == .added else { throw DAVFileError.exists }
                    try await authorize()
                    _ = try source.checkedURL(entry.path)
                    try await DAVFiles.createFolder(endpoint: c.endpoint, username: c.username, password: c.password,
                                                    directory: directory, name: name)
                    await completed(.directory(entry.path))
                    continue
                }

                // Upload an immutable local copy so a writer changing the source during PUT
                // cannot mix file revisions. Check the original again immediately before commit.
                let temp = try source.frozenCopy(entry.path)
                let guardCommit: @Sendable () async throws -> Void = {
                    try await authorize()
                    _ = try source.checkedURL(entry.path)
                    try Task.checkCancellation()
                }
                let proof: UploadFingerprint
                let final: DAVEntry
                if entry.kind == .added {
                    (final, proof) = try await ManagedUpload.sendRecorded(file: temp.file, name: name, directory: directory,
                                                                          credentials: c, beforeUpload: guardCommit, beforeCommit: guardCommit, progress: { _, _ in })
                } else {
                    proof = try await ManagedUpload.fingerprint(temp.file)
                    guard let original = entry.remote, let approved = entry.remoteProof, entry.localProof == proof,
                          original.url.pathComponents == target.pathComponents else { throw DAVFileError.stale }
                    if rules != nil {
                        let protection = try await NativeProviderHost.protectedTrash(account: c.connectionID,
                            .init(action: .checkOverwrite, original: original.url, zeroReplacement: (original.size ?? 1) > 0 && proof.bytes == 0))
                        guard protection.globalWriteHold == nil else { throw CloudFailure(tr("已暂停写入，请在「最近删除」中复核。")) }
                        try await guardCommit()
                    }
                    final = try await ProviderDAVWrites.replace(original, to: target, contents: temp.file, c,
                        reviewedFingerprint: approved, archivePrevious: { parked, digest in
                            guard let rules, rules.versionRule(for: try BrowserSafety.relative(original.url, endpoint: c.endpoint)) != nil else { return false }
                            return try await NativeProviderHost.archiveVersion(account: c.connectionID, original: original.url, parked: parked.url, proof: digest)
                        }, beforeUpload: guardCommit, beforeCommit: guardCommit, warning: { message in
                            await report(entry.path + tr(" · ") + message)
                        }, progress: { _, _ in })
                }
                if entry.kind == .added, let rules,
                   rules.requiresVerification(try BrowserSafety.relative(final.url, endpoint: c.endpoint)) {
                    guard try await ManagedUpload.matches(final, proof: proof, credentials: c) else {
                        throw CloudFailure(tr("已上传，但内容未通过校验。请保留本机原件。"))
                    }
                }
                await completed(.file(entry.path, final, proof))
            } catch is CancellationError { throw CancellationError() }
            catch { await report(entry.path + tr(" · ") + error.localizedDescription) }
        }
    }
}

extension DropReviewItem {
    func frozenCopy(_ path: String) throws -> ConflictSnapshot {
        let name = path.isEmpty ? source.lastPathComponent : (path as NSString).lastPathComponent
        let temp = try ConflictSnapshot(name: name)
        try readFile(path) { reader in
            if fclonefileat(reader.fileDescriptor, AT_FDCWD, temp.file.path, 0) == 0 { return }
            let output = open(temp.file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard output >= 0 else { throw DropDirectory.systemError() }
            defer { close(output) }
            guard fcopyfile(reader.fileDescriptor, output, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else {
                throw DropDirectory.systemError()
            }
        }
        return temp
    }

    /// Pin the reviewed vnode for the entire read, including when an ancestor is renamed.
    func readFile<T>(_ path: String, _ read: (FileHandle) throws -> T) throws -> T {
        let file = try checkedURL(path)
        let descriptor = open(file.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw DropDirectory.systemError() }
        let reader = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? reader.close() }
        func check() throws {
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { throw DropDirectory.systemError() }
            guard let expected = stamps[path], expected.isFile, DropSourceStamp(info) == expected else {
                throw CloudFailure(tr("源文件在读取时已更换，请重新投递。"))
            }
        }
        try check()
        let result = try read(reader)
        try check()
        _ = try checkedURL(path)
        return result
    }

    /// A parent can be replaced by a link even if the final component is a regular file.
    func checkedURL(_ path: String) throws -> URL {
        let changed = CloudFailure(tr("源文件或上级目录在检查后发生变化，请重新投递。"))
        guard let reviewedRoot = stamps[""], try DropSourceStamp(source) == reviewedRoot else { throw changed }
        if path.isEmpty && !reviewedRoot.isFile { throw changed }
        var file = source
        var prefix = ""
        for component in path.split(separator: "/").map(String.init) {
            prefix = prefix.isEmpty ? component : prefix + "/" + component
            file.appendPathComponent(component)
            guard let expected = stamps[prefix], try DropSourceStamp(file) == expected else { throw changed }
        }
        return file
    }
}
