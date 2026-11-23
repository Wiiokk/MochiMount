import FileProvider
import Foundation
import UniformTypeIdentifiers

extension ProviderService {
    func transferActivity(reply: @escaping (Data?, String?) -> Void) {
        do { reply(try ProviderActivity.shared.snapshot(domain), nil) }
        catch { reply(nil, "无法读取原生访达传输记录。") }
    }
}

private struct CreationReceipt: Codable {
    let id: String
    let version: Data
}

private final class WriteProgress: @unchecked Sendable {
    let progress = Progress(totalUnitCount: 1)
    let row = UUID()
    let domain: NSFileProviderDomain
    let name: String
    private let lock = NSLock()
    private var warning = ""
    init(_ domain: NSFileProviderDomain, _ name: String) {
        self.domain = domain
        self.name = name
        ProviderActivity.shared.record(domain: domain, id: row, name: name)
    }
    func checkpoint(_ note: String) {
        ProviderActivity.shared.record(domain: domain, id: row, name: name, message: note)
    }
    func setWarning(_ value: String) {
        lock.lock()
        defer { lock.unlock() }
        warning = value
    }
    func update(_ sent: Int64, _ total: Int64) {
        progress.totalUnitCount = max(1, total)
        progress.completedUnitCount = sent
        ProviderActivity.shared.record(domain: domain, id: row, name: name, done: sent, total: total)
    }
    func finish(_ error: Error? = nil) {
        lock.lock()
        let notice = warning
        lock.unlock()
        if error == nil { progress.completedUnitCount = progress.totalUnitCount }
        let state = error == nil ? "succeeded" : (error is CancellationError ? "cancelled" : "failed")
        ProviderActivity.shared.record(domain: domain, id: row, name: name, state: state, message: error?.localizedDescription ?? notice)
    }
}

extension NativeProvider {
    private func writeError(_ error: Error) -> Error {
        let mapped = providerError(error) as NSError
        if mapped.domain == NSCocoaErrorDomain || mapped.domain == NSFileProviderErrorDomain { return mapped }
        let code: NSFileProviderError.Code
        switch error {
        case ProviderWriteError.readOnly: return CocoaError(.fileWriteVolumeReadOnly)
        case DAVProbeError.http(507): code = .insufficientQuota
        case ProviderWriteError.versionChanged, ProviderWriteError.missingValidation, ProviderWriteError.fileType,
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
    }

    private func collision(_ entry: DAVEntry, _ c: DAVAccessCredentials) throws -> NSError {
        NSError.fileProviderErrorForCollision(with: try item(entry, using: c))
    }

    private func checkedContents(_ url: URL) throws -> URL {
        let fork = url.appendingPathComponent("..namedfork/rsrc")
        if let size = try? fork.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 {
            throw NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.cannotSynchronize.rawValue,
                          userInfo: [NSLocalizedDescriptionKey: "文件含资源分支，WebDAV 无法完整保存。请在访达压缩后上传，本地文件已保留。"])
        }
        return url
    }

    func createItem(basedOn itemTemplate: NSFileProviderItem, fields: NSFileProviderItemFields,
                    contents url: URL?, options: NSFileProviderCreateItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        let job = WriteProgress(domain, itemTemplate.filename)
        let task = Task {
            do {
                try enforceWritable()
                let c = try credentials()
                let dir = try self.url(for: itemTemplate.parentItemIdentifier, using: c)
                let target = try DAVFiles.safeChildURL(endpoint: c.endpoint, directory: dir, name: itemTemplate.filename)
                let isDir = itemTemplate.contentType?.conforms(to: .directory) == true
                if itemTemplate.contentType?.conforms(to: .symbolicLink) == true { throw ProviderWriteError.fileType }
                let receipt = try ProviderStorage.directory(domain)
                    .appendingPathComponent("create-" + ProviderStorage.key(itemTemplate.itemIdentifier.rawValue))
                var remote = try await DAVFiles.metadata(at: target, credentials: c)
                if let existing = remote {
                    let known = try self.item(existing, using: c)
                    let prior = try? JSONDecoder().decode(CreationReceipt.self, from: Data(contentsOf: receipt))
                    let replayed = prior?.id == known.itemIdentifier.rawValue && prior?.version == known.itemVersion.contentVersion
                    guard replayed || (options.contains(.mayAlreadyExist) && existing.isDirectory == isDir && (isDir || url == nil)) else {
                        throw try collision(existing, c)
                    }
                } else if isDir {
                    try await DAVFiles.createFolder(endpoint: c.endpoint, username: c.username, password: c.password,
                                                    directory: dir, name: itemTemplate.filename)
                } else if let url {
                    try await ManagedUpload.send(file: checkedContents(url), name: itemTemplate.filename, directory: dir,
                                                 credentials: c, progress: { job.update($0, $1) })
                } else if options.contains(.mayAlreadyExist) {
                    job.finish()
                    completionHandler(nil, [], false, nil)
                    return
                } else {
                    let empty = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    try Data().write(to: empty, options: .withoutOverwriting)
                    defer { try? FileManager.default.removeItem(at: empty) }
                    try await ManagedUpload.send(file: empty, name: itemTemplate.filename, directory: dir, credentials: c,
                                                 progress: { job.update($0, $1) })
                }
                if remote == nil { remote = try await ProviderDAVWrites.require(target, c) }
                guard let remote else { throw ProviderWriteError.missingContents }
                let result = try item(remote, using: c)
                let savedReceipt = CreationReceipt(id: result.itemIdentifier.rawValue, version: result.itemVersion.contentVersion)
                try JSONEncoder().encode(savedReceipt).write(to: receipt, options: .atomic)
                try ProviderLocalMetadata.update(itemTemplate, fields: fields, domain: domain, identifier: result.itemIdentifier)
                let saved = try item(remote, using: c)
                signal([saved.parentItemIdentifier])
                job.finish()
                completionHandler(saved, [], false, nil)
            } catch {
                var failure = error
                if case DAVFileError.exists = error, let c = try? credentials(),
                   let dir = try? self.url(for: itemTemplate.parentItemIdentifier, using: c),
                   let path = try? DAVFiles.safeChildURL(endpoint: c.endpoint, directory: dir, name: itemTemplate.filename),
                   let existing = try? await ProviderDAVWrites.require(path, c),
                   let conflict = try? collision(existing, c) { failure = conflict }
                job.finish(failure)
                completionHandler(nil, [], false, writeError(failure))
            }
        }
        job.progress.cancellationHandler = { task.cancel() }
        return job.progress
    }

    func modifyItem(_ changed: NSFileProviderItem, baseVersion version: NSFileProviderItemVersion,
                    changedFields fields: NSFileProviderItemFields, contents newContents: URL?,
                    options: NSFileProviderModifyItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        let job = WriteProgress(domain, changed.filename)
        let task = Task {
            do {
                try enforceWritable()
                let c = try credentials()
                let id = changed.itemIdentifier
                let source = try self.url(for: id, using: c)
                guard let current = try await DAVFiles.metadata(at: source, credentials: c) else {
                    throw NSError.fileProviderErrorForNonExistentItem(withIdentifier: id)
                }
                let old = try item(current, using: c)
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
                let moving = target.pathComponents != current.url.pathComponents
                let strict: Bool
                if #available(macOS 26, *) { strict = options.contains(.failOnConflict) } else { strict = false }
                if (hasContent || moving || strict), old.itemVersion.contentVersion != version.contentVersion {
                    guard !strict, hasContent, let newContents else { throw ProviderWriteError.versionChanged }
                    let copy = try await ProviderDAVWrites.saveConflict(file: checkedContents(newContents), preferred: target.lastPathComponent,
                                                                       parent: target.deletingLastPathComponent(), c: c,
                                                                       progress: { job.update($0, $1) })
                    let conflict = try item(copy, using: c)
                    try ProviderLocalMetadata.update(changed, fields: fields, domain: domain, identifier: conflict.itemIdentifier)
                    signal([old.parentItemIdentifier, conflict.parentItemIdentifier])
                    job.setWarning("另一台设备已修改原件；本地更改已同步为“" + copy.name + "”。")
                    job.finish()
                    completionHandler(old, [], true, nil)
                    return
                }
                if strict, old.itemVersion.metadataVersion != version.metadataVersion {
                    throw ProviderWriteError.versionChanged
                }
                if moving, let existing = try await DAVFiles.metadata(at: target, credentials: c) { throw try collision(existing, c) }
                if hasContent {
                    guard let newContents else { throw ProviderWriteError.missingContents }
                    result = try await ProviderDAVWrites.replace(current, to: target, contents: checkedContents(newContents), c,
                                                                 recovery: { job.checkpoint($0) }, warning: { job.setWarning($0) }, progress: { job.update($0, $1) })
                } else if moving {
                    result = try await ProviderDAVWrites.rename(current, to: target, c)
                }
                if moving { try relocate(id, to: result.url, using: c) }
                try ProviderLocalMetadata.update(changed, fields: fields, domain: domain, identifier: id)
                let saved = try item(result, using: c)
                signal([old.parentItemIdentifier, saved.parentItemIdentifier])
                job.finish()
                completionHandler(saved, [], false, nil)
            } catch {
                job.finish(error)
                completionHandler(nil, [], false, writeError(error))
            }
        }
        job.progress.cancellationHandler = { task.cancel() }
        return job.progress
    }

    func deleteItem(identifier: NSFileProviderItemIdentifier, baseVersion version: NSFileProviderItemVersion,
                    options: NSFileProviderDeleteItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        let task = Task {
            do {
                guard identifier != .rootContainer else { throw DAVFileError.invalidPath }
                let c = try credentials()
                let target = try self.url(for: identifier, using: c)
                guard let remote = try await DAVFiles.metadata(at: target, credentials: c) else {
                    try forget(identifier)
                    completionHandler(nil)
                    return
                }
                let old = try item(remote, using: c)
                guard try !isReadOnly(), old.itemVersion.contentVersion == version.contentVersion else {
                    throw NSError.fileProviderErrorForRejectedDeletion(of: old)
                }
                let job = WriteProgress(domain, old.filename)
                do {
                    try await ProviderDAVWrites.delete(remote, recursive: options.contains(.recursive), c, recovery: { job.checkpoint($0) })
                    job.finish()
                } catch {
                    job.finish(error)
                    switch error {
                    case ProviderWriteError.directoryNotEmpty: throw NSFileProviderError(.directoryNotEmpty)
                    case ProviderWriteError.versionChanged: throw NSError.fileProviderErrorForRejectedDeletion(of: old)
                    default: throw error
                    }
                }
                try forget(identifier)
                try ProviderLocalMetadata.remove(domain: domain, identifier: identifier)
                signal([old.parentItemIdentifier])
                progress.completedUnitCount = 1
                completionHandler(nil)
            } catch { completionHandler(writeError(error)) }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }
}
