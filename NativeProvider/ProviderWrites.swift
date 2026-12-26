import FileProvider
import Foundation
import UniformTypeIdentifiers

extension ProviderService {
    func transferActivity(reply: @escaping (Data?, String?) -> Void) {
        do { reply(try ProviderActivity.shared.snapshot(domain), nil) }
        catch { reply(nil, tr("无法读取原生访达传输记录。")) }
    }
}

/// Durable proof for the gap between MKCOL and committing the item to SQLite.
/// The file name also binds the receipt to this Finder request and account.
struct PendingFolderCreation: Codable {
    let entry: DAVEntry
    let recorded: Date

    func matches(_ other: DAVEntry, target: URL, now: Date = Date()) -> Bool {
        let age = now.timeIntervalSince(recorded)
        guard (0...900).contains(age), entry.isDirectory, other.isDirectory,
              entry.url.standardized == other.url.standardized,
              entry.url.path == target.path, entry.name == other.name else { return false }
        if let created = entry.createdAt { return other.createdAt == created }
        if let tag = entry.etag, DAVFiles.isStrongETag(tag) { return other.etag == tag }
        return false
    }
}

struct CreationReceipt: Codable {
    let id: String
    let version: Data

    func acceptsReplay(id: String, version: Data, existing: DAVEntry, directory: Bool,
                       contents: URL?, credentials: DAVAccessCredentials) async throws -> Bool {
        guard self.id == id, self.version == version, existing.isDirectory == directory else { return false }
        guard !directory, let contents else { return true }
        // Finder may supply a newer clone after a crash, even with the same template ID and remote version.
        let proof = try await ManagedUpload.fingerprint(contents)
        guard try await ManagedUpload.matches(existing, proof: proof, credentials: credentials) else {
            throw DAVFileError.exists
        }
        return true
    }
}

extension NativeProvider {
    private func writeError(_ error: Error) -> Error {
        let cause = ManagedUpload.cause(error)
        if case ManagedUploadError.sourceRemoved = cause { return CocoaError(.userCancelled) }
        if ManagedUpload.canRecover(error) { return NSFileProviderError(.serverUnreachable) }
        let mapped = providerError(cause) as NSError
        if mapped.domain == NSCocoaErrorDomain || mapped.domain == NSFileProviderErrorDomain { return mapped }
        let code: NSFileProviderError.Code
        switch cause {
        case ProviderWriteError.readOnly: return CocoaError(.fileWriteVolumeReadOnly)
        case DAVProbeError.http(507): code = .insufficientQuota
        case ProviderWriteError.versionChanged, ProviderWriteError.missingValidation, ProviderWriteError.fileType,
             ProtectedTrash.Failure.safety, ProviderWriteError.contentMismatch, ProviderWriteError.incompleteDirectory,
             ProviderWriteError.recovery, DAVFileError.invalidName, is Pan123WebDAV.NameError: code = .cannotSynchronize
        default:
            return NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                           userInfo: [NSLocalizedDescriptionKey: error.localizedDescription])
        }
        return NSError(domain: NSFileProviderErrorDomain, code: code.rawValue,
                       userInfo: [NSLocalizedDescriptionKey: error.localizedDescription])
    }

    private func enforceWritable() throws {
        if try isReadOnly() { throw ProviderWriteError.readOnly }
        try ProtectedTrash(credentials()).requireSafeWrite()
    }

    private func collision(_ entry: DAVEntry, _ c: DAVAccessCredentials) throws -> NSError {
        NSError.fileProviderErrorForCollision(with: try item(entry, using: c))
    }

    private func checkedContents(_ url: URL) throws -> URL {
        let fork = url.appendingPathComponent("..namedfork/rsrc")
        if let size = try? fork.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 {
            throw NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.cannotSynchronize.rawValue,
                          userInfo: [NSLocalizedDescriptionKey: tr("文件含资源分支，WebDAV 无法完整保存。请在访达压缩后上传，本地文件已保留。")])
        }
        return url
    }

    func createItem(basedOn itemTemplate: NSFileProviderItem, fields: NSFileProviderItemFields,
                    contents url: URL?, options: NSFileProviderCreateItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        let isDir = itemTemplate.contentType?.conforms(to: .directory) == true
        let job = ProviderTransferProgress(domain, itemTemplate.filename, direction: .upload,
            context: .init(parentID: itemTemplate.parentItemIdentifier.rawValue, operation: isDir ? "createFolder" : "create",
                           sourceUploadID: itemTemplate.itemIdentifier.rawValue))
        let origin = ProviderUploadOrigin()
        let key = ProviderPendingWrites.Key(domain: domain.identifier.rawValue, item: itemTemplate.itemIdentifier.rawValue)
        guard ProviderPendingWrites.shared.insert(origin, for: key, onlyIfIdle: true) else {
            completionHandler(nil, [], false, NSFileProviderError(.serverUnreachable))
            return job.progress
        }
        let task = Task {
            defer { ProviderPendingWrites.shared.remove(origin, for: key) }
            guard ProviderPendingWrites.shared.beginOperation(key.domain) else {
                completionHandler(nil, [], false, NSFileProviderError(.serverUnreachable))
                return
            }
            defer { ProviderPendingWrites.shared.endOperation(key.domain) }
            do {
                try enforceWritable()
                let c = try credentials()
                let dir = try self.url(for: itemTemplate.parentItemIdentifier, using: c)
                job.setDestinationName(itemTemplate.parentItemIdentifier == .rootContainer ? tr("授权目录") : dir.lastPathComponent)
                let target = try DAVFiles.safeChildURL(endpoint: c.endpoint, directory: dir, name: itemTemplate.filename)
                try ProtectedTrash(c).guardUserPath(target)
                let importPath = FolderImports.Path(account: domain.identifier.rawValue,
                    parts: try ProtectedTrash.path(target, under: c.endpoint))
                try FolderImports.shared.begin(importPath, origin: origin)
                defer { FolderImports.shared.finish(origin) }
                await origin.watch(domain: domain, parent: itemTemplate.parentItemIdentifier, name: itemTemplate.filename)
                try Task.checkCancellation()
                if itemTemplate.contentType?.conforms(to: .symbolicLink) == true { throw ProviderWriteError.fileType }
                let receipt = try ProviderStorage.directory(domain)
                    .appendingPathComponent("create-" + ProviderStorage.key(itemTemplate.itemIdentifier.rawValue))
                let folderState = receipt.appendingPathExtension("folder")
                let state = receipt.appendingPathExtension("upload")
                let interrupted = try? JSONDecoder().decode(InterruptedUpload.self, from: Data(contentsOf: state))
                var uploadedProof: UploadFingerprint?
                var verified = false
                var remote = try await DAVFiles.metadata(at: target, credentials: c)
                if let existing = remote {
                    let folderProof = isDir ? try? JSONDecoder().decode(PendingFolderCreation.self, from: Data(contentsOf: folderState)) : nil
                    let resumedFolder = folderProof?.matches(existing, target: target) == true
                    let known = try self.item(existing, using: c)
                    let prior = try? JSONDecoder().decode(CreationReceipt.self, from: Data(contentsOf: receipt))
                    let replayed = try await prior?.acceptsReplay(id: known.itemIdentifier.rawValue, version: known.itemVersion.contentVersion,
                        existing: existing, directory: isDir, contents: try url.map(checkedContents), credentials: c) == true
                    if !replayed && !isDir, let interrupted, interrupted.target == target, let proof = interrupted.fingerprint {
                        if let url, try await ManagedUpload.fingerprint(checkedContents(url)) != proof {
                            throw try collision(existing, c)
                        }
                        remote = try await ManagedUpload.recover(interrupted, at: target, credentials: c)
                        uploadedProof = proof
                        guard remote != nil else { throw NSFileProviderError(.serverUnreachable) }
                        verified = true
                    } else if !replayed && !resumedFolder && !(options.contains(.mayAlreadyExist) && existing.isDirectory == isDir && (isDir || url == nil)) {
                        throw try collision(existing, c)
                    } else if replayed, !isDir, url != nil {
                        verified = true // acceptsReplay already compared the bytes with the supplied clone.
                    }
                } else if isDir {
                    try enforceWritable()
                    try origin.beginCommit()
                    try await DAVFiles.createFolder(endpoint: c.endpoint, username: c.username, password: c.password,
                                                    directory: dir, name: itemTemplate.filename)
                    let created = try await ProviderDAVWrites.require(target, c)
                    guard created.isDirectory else { throw DAVFileError.exists }
                    FolderImports.shared.created(importPath, entry: created, proof: nil)
                    try JSONEncoder().encode(PendingFolderCreation(entry: created, recorded: Date()))
                        .write(to: folderState, options: .atomic)
                    remote = created
                } else if let url {
                    if let interrupted { try await ManagedUpload.discardStaging(interrupted, credentials: c) }
                    let upload = try await ManagedUpload.sendRecorded(file: checkedContents(url), name: itemTemplate.filename, directory: dir,
                        credentials: c, beforeCommit: { try self.enforceWritable(); try origin.beginCommit() }, checkpoint: { value in
                            try JSONEncoder().encode(value).write(to: state, options: .atomic)
                        }, progress: { job.update($0, $1) })
                    FolderImports.shared.created(importPath, entry: upload.entry, proof: upload.proof)
                    remote = upload.entry
                    uploadedProof = upload.proof
                } else if options.contains(.mayAlreadyExist) {
                    job.finish()
                    completionHandler(nil, [], false, nil)
                    return
                } else {
                    if (itemTemplate.documentSize ?? nil)?.int64Value ?? 0 > 0 {
                        throw ProviderWriteError.missingContents
                    }
                    let empty = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    try Data().write(to: empty, options: .withoutOverwriting)
                    defer { try? FileManager.default.removeItem(at: empty) }
                    let upload = try await ManagedUpload.sendRecorded(file: empty, name: itemTemplate.filename, directory: dir, credentials: c,
                        beforeCommit: { try self.enforceWritable(); try origin.beginCommit() }, checkpoint: { value in
                            try JSONEncoder().encode(value).write(to: state, options: .atomic)
                        }, progress: { job.update($0, $1) })
                    FolderImports.shared.created(importPath, entry: upload.entry, proof: upload.proof)
                    remote = upload.entry
                    uploadedProof = upload.proof
                }
                if remote == nil { remote = try await ProviderDAVWrites.require(target, c) }
                guard let remote else { throw ProviderWriteError.missingContents }
                if let uploadedProof, !verified, try await ProtectedTrash(c).needsVerification(at: target,
                    lookup: { try self.index.protectedFolderURL($0, endpoint: c.endpoint) }) {
                    job.checkpoint(tr("正在回读云端文件，核对 SHA-256。"))
                    // Once committed, finish verification even if Finder cancels the original request.
                    guard try await Task.detached(operation: {
                        try await ManagedUpload.matches(remote, proof: uploadedProof, credentials: c)
                    }).value else { throw ProviderWriteError.contentMismatch }
                    verified = true
                }
                let result = try item(remote, using: c)
                job.identify(result)
                if let uploadedProof {
                    try index.recordUpload(uploadedProof, for: result.itemIdentifier)
                    job.recordProof(uploadedProof)
                }
                let savedReceipt = CreationReceipt(id: result.itemIdentifier.rawValue, version: result.itemVersion.contentVersion)
                try JSONEncoder().encode(savedReceipt).write(to: receipt, options: .atomic)
                if isDir { try? FileManager.default.removeItem(at: folderState) }
                else { try? FileManager.default.removeItem(at: state) }
                try ProviderLocalMetadata.update(itemTemplate, fields: fields, domain: domain, identifier: result.itemIdentifier)
                let saved = try item(remote, using: c)
                origin.recordReceipt(id: saved.itemIdentifier.rawValue, version: saved.itemVersion.contentVersion)
                signal([saved.parentItemIdentifier])
                var confirmation = UploadConfirmation(remote)
                if verified { confirmation?.contentVerifiedAt = Date() }
                job.finish(confirmedUpload: confirmation)
                completionHandler(saved, [], false, nil)
            } catch {
                var failure = error
                if case DAVFileError.exists = error, let c = try? credentials(),
                   let dir = try? self.url(for: itemTemplate.parentItemIdentifier, using: c),
                   let path = try? DAVFiles.safeChildURL(endpoint: c.endpoint, directory: dir, name: itemTemplate.filename),
                   let existing = try? await ProviderDAVWrites.require(path, c),
                   let conflict = try? collision(existing, c) { failure = conflict }
                if case ManagedUploadError.sourceRemoved = failure { job.finish(failure, sourceRemoved: true) }
                else { job.finish(failure) }
                completionHandler(nil, [], false, writeError(failure))
            }
        }
        origin.attach { task.cancel() }
        job.progress.cancellationHandler = { origin.cancel() }
        return job.progress
    }

    func modifyItem(_ changed: NSFileProviderItem, baseVersion version: NSFileProviderItemVersion,
                    changedFields fields: NSFileProviderItemFields, contents newContents: URL?,
                    options: NSFileProviderModifyItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        let operation: String
        if fields.contains(.parentItemIdentifier) { operation = "move" }
        else if fields.contains(.filename) { operation = "rename" }
        else if fields.contains(.contents) { operation = "modify" }
        else { operation = "metadata" }
        let job = ProviderTransferProgress(domain, changed.filename, direction: .upload, reportsFailure: fields != .lastUsedDate,
            context: .init(itemID: changed.itemIdentifier.rawValue, parentID: changed.parentItemIdentifier.rawValue, operation: operation))
        let origin = ProviderUploadOrigin()
        let key = ProviderPendingWrites.Key(domain: domain.identifier.rawValue, item: changed.itemIdentifier.rawValue)
        if fields.contains(.contents) { ProviderPendingWrites.shared.insert(origin, for: key) }
        let task = Task {
            defer { ProviderPendingWrites.shared.remove(origin, for: key) }
            guard ProviderPendingWrites.shared.beginOperation(key.domain) else {
                completionHandler(nil, [], false, NSFileProviderError(.serverUnreachable))
                return
            }
            defer { ProviderPendingWrites.shared.endOperation(key.domain) }
            do {
                if fields == .lastUsedDate && newContents == nil {
                    let strict: Bool
                    if #available(macOS 26, *) { strict = options.contains(.failOnConflict) } else { strict = false }
                    if let saved = try ProviderLastUse.acknowledge(changed, base: strict ? version : nil,
                                                                 domain: domain, index: index, readOnly: isReadOnly()) {
                        signal([saved.parentItemIdentifier])
                        job.finish()
                        completionHandler(saved, [], false, nil)
                        return
                    }
                }
                try enforceWritable()
                let c = try credentials()
                if fields.contains(.contents) {
                    await origin.watch(domain: domain, parent: changed.parentItemIdentifier, name: changed.filename)
                    try Task.checkCancellation()
                }
                let id = changed.itemIdentifier
                let source = try self.url(for: id, using: c)
                try ProtectedTrash(c).guardUserPath(source)
                guard let current = try await DAVFiles.metadata(at: source, credentials: c) else {
                    throw NSError.fileProviderErrorForNonExistentItem(withIdentifier: id)
                }
                let old = try item(current, using: c)
                job.identify(old)
                var result = current
                let structural = fields.contains(.filename) || fields.contains(.parentItemIdentifier)
                let hasContent = fields.contains(.contents) && !current.isDirectory
                let target: URL
                if structural {
                    guard id != .rootContainer else { throw DAVFileError.invalidPath }
                    let parent = fields.contains(.parentItemIdentifier) ? changed.parentItemIdentifier : old.parentItemIdentifier
                    let name = fields.contains(.filename) ? changed.filename : old.filename
                    target = try DAVFiles.safeChildURL(endpoint: c.endpoint, directory: self.url(for: parent, using: c), name: name)
                } else { target = current.url }
                try ProtectedTrash(c).guardUserPath(target)
                let moving = target.pathComponents != current.url.pathComponents
                let verify = hasContent ? try await ProtectedTrash(c).needsVerification(at: target, from: current.url,
                    lookup: { try self.index.protectedFolderURL($0, endpoint: c.endpoint) }) : false
                let strict: Bool
                if #available(macOS 26, *) { strict = options.contains(.failOnConflict) } else { strict = false }
                var sameContent = old.itemVersion.contentVersion == version.contentVersion
                if !sameContent, moving, !current.isDirectory, !hasContent, newContents == nil,
                   old.itemIdentifier == id,
                   try index.followsRename(id, at: current.url, endpoint: c.endpoint, base: version.contentVersion,
                                           live: old.itemVersion.contentVersion) {
                    if let baseline = try index.uploadBaseline(for: id) {
                        sameContent = try await ManagedUpload.matches(current, proof: baseline.fingerprint, credentials: c)
                    } else {
                        // No local upload proof for cloud-only files. Only accept the
                        // exact MOVE receipt with a stable, strong DAV version.
                        sameContent = !strict && current.etag?.hasPrefix("\"") == true && current.modifiedAt != nil
                    }
                }
                if (hasContent || moving || strict), !sameContent {
                    guard !strict, hasContent, let newContents else { throw ProviderWriteError.versionChanged }
                    let copy = try await ProviderDAVWrites.saveConflict(file: checkedContents(newContents), preferred: target.lastPathComponent,
                                                                       parent: target.deletingLastPathComponent(), c: c, verifyContents: verify,
                                                                       record: { entry, proof in
                                                                           let id = try self.item(entry, using: c).itemIdentifier
                                                                           try self.index.recordUpload(proof, for: id)
                                                                           job.recordProof(proof)
                                                                       }, beforeCommit: { try self.enforceWritable(); try origin.beginCommit() },
                                                                       progress: { job.update($0, $1) })
                    let conflict = try item(copy, using: c)
                    job.savedConflict(conflict)
                    try ProviderLocalMetadata.update(changed, fields: fields, domain: domain, identifier: conflict.itemIdentifier)
                    signal([old.parentItemIdentifier, conflict.parentItemIdentifier])
                    var confirmation = UploadConfirmation(copy)
                    if verify { confirmation?.contentVerifiedAt = Date() }
                    job.finish(confirmedUpload: confirmation)
                    completionHandler(old, [], true, nil)
                    return
                }
                if strict, old.itemVersion.metadataVersion != version.metadataVersion {
                    throw ProviderWriteError.versionChanged
                }
                if moving, let existing = try await DAVFiles.metadata(at: target, credentials: c) { throw try collision(existing, c) }
                let guardrail = ProtectedTrash(providerCredentials: c)
                if moving && !current.isDirectory && current.url.pathExtension.lowercased() != target.pathExtension.lowercased() {
                    try guardrail.checkRisk(.suffix, url: target)
                }
                if hasContent {
                    guard let newContents else { throw ProviderWriteError.missingContents }
                    let contents = try checkedContents(newContents)
                    guard let length = try contents.resourceValues(forKeys: [.fileSizeKey]).fileSize else { throw ProviderWriteError.missingContents }
                    if length == 0 && current.size != 0 {
                        try guardrail.checkRisk(.empty, url: current.url, version: current.etag)
                    }
                    try guardrail.checkRisk(.overwrite, url: current.url)
                    result = try await ProviderDAVWrites.replace(current, to: target, contents: contents, c,
                                                                 verifyContents: verify,
                                                                 archivePrevious: { parked, proof in
                                                                     try await ProtectedTrash(providerCredentials: c).archiveVersion(
                                                                         original: current.url, parked: parked.url, proof: proof,
                                                                         lookup: { try self.index.protectedFolderURL($0, endpoint: c.endpoint) })
                                                                 },
                                                                 record: { _, proof in
                                                                     job.recordProof(proof)
                                                                     do { try self.index.recordUpload(proof, for: id) }
                                                                     catch { job.setWarning(tr("新版本已提交，但本机未能保存上传指纹。")) }
                                                                 }, recovery: { job.checkpoint($0) }, beforeCommit: { try self.enforceWritable(); try origin.beginCommit() },
                                                                 warning: { job.setWarning($0) }, progress: { job.update($0, $1) })
                } else if moving {
                    if current.isDirectory {
                        try await ProtectedTrash(c).trackFolderMove(from: current.url, item: id.rawValue,
                            lookup: { try self.index.protectedFolderURL($0, endpoint: c.endpoint) })
                    }
                    try enforceWritable()
                    result = try await ProviderDAVWrites.rename(current, to: target, c)
                }
                if moving { try relocate(id, to: result.url, using: c) }
                try ProviderLocalMetadata.update(changed, fields: fields, domain: domain, identifier: id)
                let saved = try item(result, using: c)
                if moving, !hasContent, !result.isDirectory, saved.itemIdentifier == id {
                    do {
                        try index.rememberRename(id, at: result.url, endpoint: c.endpoint,
                                                 from: old.itemVersion.contentVersion, to: saved.itemVersion.contentVersion)
                    } catch { job.setWarning(tr("已改名，但未能保存版本衔接记录。请待访达刷新后再改名。")) }
                }
                job.identify(saved)
                origin.recordReceipt(id: saved.itemIdentifier.rawValue, version: saved.itemVersion.contentVersion)
                signal([old.parentItemIdentifier, saved.parentItemIdentifier])
                var confirmation = hasContent ? UploadConfirmation(result) : nil
                if hasContent { confirmation?.contentVerifiedAt = Date() }
                job.finish(confirmedUpload: confirmation)
                completionHandler(saved, [], false, nil)
            } catch {
                let retryable: Bool
                switch error {
                case DAVProbeError.network, DAVProbeError.http(408), DAVProbeError.http(429),
                     DAVProbeError.http(500...599), DAVFileError.locked, ManagedUploadError.stage:
                    retryable = fields.contains(.contents) && !fields.contains(.filename) && !fields.contains(.parentItemIdentifier)
                default: retryable = false
                }
                if case ManagedUploadError.sourceRemoved = error { job.finish(error, sourceRemoved: true) }
                else { job.finish(error, retryKind: retryable ? "upload" : nil) }
                completionHandler(nil, [], false, writeError(error))
            }
        }
        origin.attach { task.cancel() }
        job.progress.cancellationHandler = { origin.cancel() }
        return job.progress
    }

    private func deletionTarget(_ identifier: NSFileProviderItemIdentifier, using c: DAVAccessCredentials) throws -> (URL, CreationReceipt?)? {
        func known(_ id: NSFileProviderItemIdentifier) throws -> URL? {
            do { return try url(for: id, using: c) }
            catch let error as NSError where error.domain == NSFileProviderErrorDomain && error.code == NSFileProviderError.noSuchItem.rawValue {
                return nil
            }
        }
        if let target = try known(identifier) { return (target, nil) }
        let source = try ProviderStorage.directory(domain).appendingPathComponent("create-" + ProviderStorage.key(identifier.rawValue))
        let receipt: CreationReceipt
        do { receipt = try JSONDecoder().decode(CreationReceipt.self, from: Data(contentsOf: source)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        guard let target = try known(.init(receipt.id)) else { return nil }
        return (target, receipt)
    }

    func deleteItem(identifier: NSFileProviderItemIdentifier, baseVersion version: NSFileProviderItemVersion,
                    options: NSFileProviderDeleteItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        let task = Task {
            let account = domain.identifier.rawValue
            guard ProviderPendingWrites.shared.beginOperation(account) else {
                completionHandler(NSFileProviderError(.serverUnreachable))
                return
            }
            defer { ProviderPendingWrites.shared.endOperation(account) }
            let note = UUID()
            let cached = try? index.cachedEntry(for: identifier)
            var name = cached.map { tr("删除“") + $0.entry.name + "”" } ?? tr("访达删除操作")
            var context = ProviderIssueContext(itemID: cached == nil ? nil : identifier.rawValue, parentID: cached?.parent.rawValue, operation: "delete")
            do {
                guard identifier != .rootContainer else { throw DAVFileError.invalidPath }
                // An obsolete directory deletion must not cancel a write on the
                // recovered ID. Return the last committed metadata directly to
                // Finder, without touching DAV or producing a new failed job.
                if let cached, ProviderItem.isRetiredFolderVersion(version.contentVersion, for: cached.entry) {
                    let current = try ProviderItem(id: identifier, parent: cached.parent, entry: cached.entry,
                                                   domain: domain, readOnly: try isReadOnly())
                    completionHandler(NSError.fileProviderErrorForRejectedDeletion(of: current))
                    return
                }
                try enforceWritable()
                let key = ProviderPendingWrites.Key(domain: domain.identifier.rawValue, item: identifier.rawValue)
                let racedWrites = await ProviderPendingWrites.shared.beginDelete(key)
                defer { ProviderPendingWrites.shared.endDelete(key) }
                try Task.checkCancellation()
                let c = try credentials()
                guard let (target, provisional) = try deletionTarget(identifier, using: c) else {
                    completionHandler(nil)
                    return
                }
                let stableID = provisional.map { NSFileProviderItemIdentifier($0.id) } ?? identifier
                // Check persisted refusals before consulting today's directory
                // size or an import manifest. An old, throttled Finder delete
                // must not become a new authorization after the app restarts.
                let previousRefusal = try ProviderActivity.shared.hasRejectedDeletion(domain, item: stableID.rawValue) {
                    try index.ancestors(of: stableID).map(\.rawValue)
                }
                guard let remote = try await DAVFiles.metadata(at: target, credentials: c) else {
                    // Do not forget a protected ID on a single negative lookup.
                    if try previousRefusal || ProtectedTrash(c).blocksRemoval(target) {
                        throw NSFileProviderError(.serverUnreachable)
                    }
                    try await ProtectedTrash(c).acknowledgeMissing(stableID.rawValue)
                    try forget(stableID)
                    completionHandler(nil)
                    return
                }
                let old = try item(remote, using: c)
                name = tr("删除“") + old.filename + "”"
                context = .init(itemID: old.itemIdentifier.rawValue, parentID: old.parentItemIdentifier.rawValue, operation: "delete")
                let trash = ProtectedTrash(providerCredentials: c, deletionProgress: progress)
                if try previousRefusal || trash.blocksRemoval(remote.url) {
                    // A move to Desktop arrives as a deletion. Return the actual
                    // cloud item so macOS restores its placeholder instead of retrying.
                    ProviderActivity.shared.rejectedDeletion(domain, context: context)
                    completionHandler(NSError.fileProviderErrorForRejectedDeletion(of: old))
                    signal([old.parentItemIdentifier])
                    return
                }
                let approved = old.acceptsDeletion(base: version.contentVersion, creationReceipt: provisional?.version) { current in
                    racedWrites.contains { $0.id == stableID.rawValue && $0.version == current }
                }
                guard old.itemIdentifier == stableID, approved else {
                    // The fresh metadata lookup itself may have revived a
                    // tombstone. An old creation receipt is also generation-bound.
                    if old.itemIdentifier == stableID,
                       ProviderItem.isRetiredFolderVersion(provisional?.version ?? version.contentVersion, for: old.entry) {
                        completionHandler(NSError.fileProviderErrorForRejectedDeletion(of: old))
                        return
                    }
                    throw NSError.fileProviderErrorForRejectedDeletion(of: old)
                }
                // Recovery notes survive a process exit. A normal DELETE is not an upload.
                let activity = ProviderActivity.shared
                let checkpointName = name, checkpointContext = context
                do {
                    let recursive = options.contains(.recursive)
                    let folder = FolderImports.Path(account: domain.identifier.rawValue,
                        parts: try ProtectedTrash.path(target, under: c.endpoint))
                    if remote.isDirectory, let manifest = try await FolderImports.shared.interrupt(folder) {
                        var removed = false
                        defer { FolderImports.shared.end(folder, removed: removed) }
                        do {
                            try await manifest.verify(remote, parked: false, login: c)
                            try await ProviderDAVWrites.delete(remote, recursive: true, c,
                                validateParked: { try await manifest.verify($0, parked: true, login: c) },
                                beforeCommit: { try self.enforceWritable() })
                            removed = true
                        } catch {
                            // Never fall through to an ordinary recursive deletion on an
                            // unproven or changed import. Preserve the cloud item on ambiguity.
                            if case ProviderWriteError.recovery = error { throw error }
                            activity.record(domain: domain, id: note, name: name, state: "failed",
                                message: tr("已停止文件夹上传。未能安全清理全部云端内容，请核对原目录。") + error.localizedDescription,
                                recoveryOnly: true, context: context)
                            completionHandler(NSError.fileProviderErrorForRejectedDeletion(of: old))
                            signal([old.parentItemIdentifier])
                            return
                        }
                    } else {
                        try await trash.routeDelete(remote, key: stableID.rawValue, recursive: recursive,
                            lookup: { try self.index.protectedFolderURL($0, endpoint: c.endpoint) }) {
                            try await ProviderDAVWrites.delete(remote, recursive: recursive, c,
                                beforeCommit: { try self.enforceWritable() }, recovery: {
                                activity.record(domain: self.domain, id: note, name: checkpointName, message: $0, recoveryOnly: true, context: checkpointContext)
                            })
                        }
                    }
                } catch {
                    if case ProtectedTrash.Failure.safety = error, (try? trash.blocksRemoval(remote.url)) == true {
                        activity.rejectedDeletion(domain, context: context)
                        completionHandler(NSError.fileProviderErrorForRejectedDeletion(of: old))
                        signal([old.parentItemIdentifier])
                        return
                    }
                    if case ProtectedTrash.Failure.pendingTreeReview = error {
                        // Do not retry a second large delete behind a prior hold.
                        activity.record(domain: domain, id: note, name: name, state: "failed",
                                        message: error.localizedDescription, recoveryOnly: true, context: context,
                                        issueKind: "deletionRefused")
                        completionHandler(NSError.fileProviderErrorForRejectedDeletion(of: old))
                        signal([old.parentItemIdentifier])
                        return
                    }
                    activity.record(domain: domain, id: note, name: name, state: error is CancellationError ? "cancelled" : "failed",
                                    message: error.localizedDescription, recoveryOnly: true, context: context)
                    switch error {
                    case ProviderWriteError.directoryNotEmpty: throw NSFileProviderError(.directoryNotEmpty)
                    case ProviderWriteError.versionChanged: throw NSError.fileProviderErrorForRejectedDeletion(of: old)
                    default: throw error
                    }
                }
                try forget(stableID)
                try ProviderLocalMetadata.remove(domain: domain, identifier: stableID)
                signal([old.parentItemIdentifier])
                activity.record(domain: domain, id: note, name: name, state: "succeeded", recoveryOnly: true)
                progress.completedUnitCount = progress.totalUnitCount
                completionHandler(nil)
            } catch {
                ProviderActivity.shared.record(domain: domain, id: note, name: name, state: error is CancellationError ? "cancelled" : "failed",
                    message: error.localizedDescription, recoveryOnly: true, context: context)
                completionHandler(writeError(error))
            }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }
}
