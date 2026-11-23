import FileProvider
import Foundation

func providerError(_ error: Error) -> Error {
    if error is CancellationError { return CocoaError(.userCancelled) }
    let code: NSFileProviderError.Code
    switch error {
    case DAVProbeError.http(401), DAVProbeError.invalidCredentials: code = .notAuthenticated
    case DAVProbeError.http(404), DAVProbeError.http(410): code = .noSuchItem
    case DAVProbeError.http(403), DAVFileError.denied: return CocoaError(.fileWriteNoPermission)
    case DAVProbeError.network, DAVProbeError.http(408), DAVProbeError.http(429), DAVProbeError.http(500...599): code = .serverUnreachable
    case DAVFileError.exists: code = .filenameCollision
    case DAVFileError.stale, FileCacheError.remoteChanged: code = .versionNoLongerAvailable
    default: return error
    }
    return NSFileProviderError(code)
}

@objc(KCloudProviderExtension)
final class NativeProvider: NSObject, NSFileProviderReplicatedExtension, NSFileProviderServicing {
    let domain: NSFileProviderDomain
    let index: NativeProviderIndex
    let service: ProviderService

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        index = NativeProviderIndex(account:domain.identifier.rawValue)
        service = ProviderService(domain)
        super.init()
        Task {
            if (try? isReadOnly()) == false, let login = try? credentials() {
                await ProviderRecovery.recover(login)
            }
        }
    }
    func invalidate() { service.invalidate() }
    private func login() throws -> NativeProviderLogin {
        do { return try NativeProviderVault.read(domain:domain.identifier.rawValue) }
        catch { throw NSFileProviderError(.notAuthenticated) }
    }
    func credentials() throws -> DAVAccessCredentials {
        let c = try login()
        return .init(endpoint:c.endpoint,username:c.username,password:c.password,connectionID:domain.identifier.rawValue)
    }
    func isReadOnly() throws -> Bool { try login().readOnly }
    func url(for id: NSFileProviderItemIdentifier, using c: DAVAccessCredentials) throws -> URL { try index.url(for:id,endpoint:c.endpoint) }
    func item(_ entry: DAVEntry, using c: DAVAccessCredentials) throws -> ProviderItem {
        guard let node = try index.remember([entry],endpoint:c.endpoint).first else { return try root() }
        return try ProviderItem(id:node.0,parent:node.1,entry:node.2,domain:domain,readOnly:isReadOnly())
    }
    func relocate(_ id: NSFileProviderItemIdentifier,to url: URL,using c: DAVAccessCredentials) throws {
        try index.relocate(id,to:url,endpoint:c.endpoint)
    }
    func forget(_ id: NSFileProviderItemIdentifier) throws { try index.forget(id) }
    func signal(_ containers: [NSFileProviderItemIdentifier]) {
        guard let manager = NSFileProviderManager(for:domain) else { return }
        for id in Set(containers + [.workingSet]) { manager.signalEnumerator(for:id) { _ in } }
    }
    func root() throws -> ProviderItem {
        let root = DAVEntry(url:URL(fileURLWithPath:"/"),name:"123云盘",isDirectory:true,size:nil,createdAt:nil,modifiedAt:nil,etag:nil)
        return try ProviderItem(id:.rootContainer,parent:.rootContainer,entry:root,domain:domain,readOnly:(try? isReadOnly()) ?? false)
    }
    func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        ProviderEnumerator(provider:self,container:containerItemIdentifier)
    }
    func supportedServiceSources(for itemIdentifier: NSFileProviderItemIdentifier,
                                 completionHandler: @escaping ([NSFileProviderServiceSource]?, Error?) -> Void) -> Progress {
        completionHandler(itemIdentifier == .rootContainer ? [service] : [], nil)
        return Progress(totalUnitCount: 0)
    }
    func item(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest,
              completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        let p = Progress(totalUnitCount:1)
        let t = Task {
            do {
                if identifier == .rootContainer { completionHandler(try root(),nil); return }
                let c = try credentials()
                let target = try url(for:identifier,using:c)
                guard let entry = try await DAVFiles.metadata(at:target,credentials:c) else { throw NSFileProviderError(.noSuchItem) }
                try Task.checkCancellation()
                completionHandler(try item(entry,using:c),nil)
            } catch {completionHandler(nil,providerError(error))}
        }
        p.cancellationHandler = { t.cancel() }
        return p
    }
    func fetchContents(for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion?,
                       request: NSFileProviderRequest, completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount:1)
        let task = Task {
            var temporary: URL?
            do {
                let c = try credentials()
                let remote = try url(for:itemIdentifier,using:c)
                guard let entry = try await DAVFiles.metadata(at:remote,credentials:c), !entry.isDirectory else { throw NSFileProviderError(.noSuchItem) }
                let item = try self.item(entry,using:c)
                if let requestedVersion, requestedVersion.contentVersion != item.itemVersion.contentVersion { throw NSFileProviderError(.versionNoLongerAvailable) }
                guard let manager = NSFileProviderManager(for:domain) else { throw NSFileProviderError(.providerNotFound) }
                let file = try manager.temporaryDirectoryURL().appendingPathComponent(UUID().uuidString)
                temporary = file
                try await LocalCacheDownload.fetch(entry,credentials:c,to:file) { done, total in
                    progress.totalUnitCount = max(1,total ?? max(1,done))
                    progress.completedUnitCount = done
                }
                try Task.checkCancellation()
                guard let latest = try await DAVFiles.metadata(at: remote, credentials: c), !latest.isDirectory else {
                    throw NSFileProviderError(.noSuchItem)
                }
                let verified = try self.item(latest, using: c)
                guard verified.itemVersion.contentVersion == item.itemVersion.contentVersion else {
                    throw NSFileProviderError(.versionNoLongerAvailable)
                }
                try Task.checkCancellation()
                NativeRetentionStore(account:domain.identifier.rawValue).recordAccess(itemIdentifier)
                progress.completedUnitCount = progress.totalUnitCount
                completionHandler(file, verified, nil)
            } catch {
                if let temporary {try? FileManager.default.removeItem(at:temporary)}
                completionHandler(nil,nil,providerError(error))
            }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }
}
