import AppKit
import Darwin
import FileProvider
import Foundation

extension ProviderService {
    func verificationTarget(ticket: String, reply: @escaping (Data?, String?) -> Void) {
        do {
            guard let id = UUID(uuidString: ticket) else { throw CocoaError(.fileReadInvalidFileName) }
            let account = domain.identifier.rawValue
            let endpoint = try NativeProviderVault.read(domain: account).endpoint
            let target = try NativeProviderIndex(account: account).consumeVerification(id, endpoint: endpoint)
            reply(try JSONEncoder().encode(target), nil)
        } catch { reply(nil, "找不到本次校验请求，请在访达中重新选择文件。") }
    }

    func conflictLocations(identifier: String, reply: @escaping (Data?, String?) -> Void) {
        do {
            guard let id = UUID(uuidString: identifier),
                  let items = try ProviderActivity.shared.conflictItems(domain, id: id) else {
                reply(nil, "找不到与这条问题记录对应的两个文件。")
                return
            }
            let account = domain.identifier.rawValue
            let endpoint = try NativeProviderVault.read(domain: account).endpoint
            let index = NativeProviderIndex(account: account)
            func locate(_ id: NSFileProviderItemIdentifier) throws -> URL? {
                guard let node = try index.cachedEntry(for: id), !node.entry.isDirectory else { return nil }
                return try index.url(for: id, endpoint: endpoint)
            }
            let paths = try ConflictLocations(original: locate(items.original), copy: locate(items.copy))
            reply(try JSONEncoder().encode(paths), nil)
        } catch { reply(nil, error.localizedDescription) }
    }

    func uploadCloudCheck(identifier: String, reply: @escaping (Data?, String?) -> Void) {
        let work = Task {
            do {
                guard let id = UUID(uuidString: identifier),
                      let target = try ProviderActivity.shared.uploadTargets(domain, ids: [id])[id] else {
                    reply(nil, "已找不到可核对的上传记录。")
                    return
                }
                let key = domain.identifier.rawValue
                let login = try NativeProviderVault.read(domain: key)
                let credentials = DAVAccessCredentials(endpoint: login.endpoint, username: login.username,
                                                        password: login.password, connectionID: key)
                let index = NativeProviderIndex(account: key)
                let url = try index.url(for: target.item, endpoint: login.endpoint)
                let entry = try await DAVFiles.metadata(at: url, credentials: credentials, timeout: 18)
                let match = UploadCloudCheck.compare(entry, expectedBytes: target.expectedBytes, initial: target.confirmation)
                if !Task.isCancelled { reply(try JSONEncoder().encode(match), nil) }
            } catch {
                if !Task.isCancelled { reply(nil, error.localizedDescription) }
            }
        }
        NSXPCConnection.current()?.invalidationHandler = { work.cancel() }
    }

    func uploadCopies(request: Data, release: Bool, reply: @escaping (Data?, String?) -> Void) {
        let work = Task {
            do {
                let ids = try JSONDecoder().decode([UUID].self, from: request)
                guard ids.count <= UploadCopyResult.limit else {
                    reply(nil, "请选择不超过 \(UploadCopyResult.limit) 个项目。")
                    return
                }
                let results = try await ProviderUploadCopies.process(domain: domain, ids: ids, release: release)
                if !Task.isCancelled { reply(try JSONEncoder().encode(results), nil) }
            } catch {
                if !Task.isCancelled { reply(nil, error.localizedDescription) }
            }
        }
        NSXPCConnection.current()?.invalidationHandler = { work.cancel() }
    }
}

private enum ProviderUploadCopies {
    static func process(domain: NSFileProviderDomain, ids: [UUID], release: Bool) async throws -> [UploadCopyResult] {
        guard let manager = NSFileProviderManager(for: domain) else { throw NSFileProviderError(.providerNotFound) }
        let root = try await manager.getUserVisibleURL(for: .rootContainer)
        let access = root.startAccessingSecurityScopedResource()
        defer { if access { root.stopAccessingSecurityScopedResource() } }
        let folder = root.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let index = NativeProviderIndex(account: domain.identifier.rawValue)
        let store = NativeRetentionStore(account: domain.identifier.rawValue)
        let targets = try ProviderActivity.shared.uploadTargets(domain, ids: ids)
        var results: [UploadCopyResult] = []
        for id in ids {
            try Task.checkCancellation()
            guard let target = targets[id] else {
                results.append(.init(id: id, state: .unavailable, message: "没有可确认的上传记录。"))
                continue
            }
            do {
                let url = try await manager.getUserVisibleURL(for: target.item)
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let components = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
                var state = stat()
                guard components.count > folder.count, components.starts(with: folder), lstat(url.path, &state) == 0,
                      state.st_mode & S_IFMT == S_IFREG else {
                    results.append(.init(id: id, state: .unavailable, message: "访达中没有可识别的本地文件。"))
                    continue
                }
                if state.st_flags & UInt32(SF_DATALESS) != 0 {
                    results.append(.init(id: id, state: .cloudOnly))
                    continue
                }
                let bytes = max(0, Int64(state.st_blocks)) * 512
                if try index.ancestors(of: target.item).contains(where: store.isPinned) {
                    results.append(.init(id: id, state: .retained, bytes: bytes, message: "文件或上级文件夹已长期保留。"))
                } else if state.st_nlink > 1 {
                    results.append(.init(id: id, state: .protected, bytes: bytes, message: "本机有共享链接，已保留副本。"))
                } else if release {
                    try await NativeRetention.apply("release", id: target.item, domain: domain)
                    var after = stat()
                    let status = lstat(url.path, &after)
                    if status == 0, after.st_flags & UInt32(SF_DATALESS) != 0 {
                        results.append(.init(id: id, state: .released, bytes: bytes))
                    } else if status != 0, errno == ENOENT {
                        results.append(.init(id: id, state: .cloudOnly))
                    } else {
                        results.append(.init(id: id, state: .protected, bytes: bytes, message: "访达仍保留本机数据。请关闭预览后再试。"))
                    }
                } else {
                    results.append(.init(id: id, state: .available, bytes: bytes))
                }
            } catch is CancellationError { throw CancellationError() }
            catch { results.append(.init(id: id, state: .protected, message: error.localizedDescription)) }
        }
        return results
    }
}

extension NativeProvider {
    func openVerificationWindow(_ ticket: UUID) async throws {
        var host = Bundle.main.bundleURL
        while host.pathComponents.count > 1 {
            host.deleteLastPathComponent()
            if host.pathExtension == "app", Bundle(url: host)?.bundleIdentifier == "app.kcloudplus.desktop" {
                let link = FinderVerificationTarget.launchURL(ticket: ticket)
                _ = try await NSWorkspace.shared.open([link], withApplicationAt: host, configuration: .init())
                return
            }
        }
        throw CocoaError(.executableNotLoadable)
    }
}
