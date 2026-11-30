import FileProvider
import Foundation

enum ProviderDownload {
    static func fetch(_ remote: URL, credentials: DAVAccessCredentials, requestedVersion: NSFileProviderItemVersion?,
                      domain: NSFileProviderDomain, progress: Progress, activity: ProviderActivity = .shared,
                      job suppliedJob: ProviderTransferProgress? = nil,
                      destination: () throws -> URL, makeItem: (DAVEntry) throws -> ProviderItem) async throws -> (URL, ProviderItem) {
        let job = suppliedJob ?? ProviderTransferProgress(domain, remote.lastPathComponent, direction: .download, progress: progress, activity: activity)
        var temporary: URL?
        do {
            try Task.checkCancellation()
            guard let entry = try await DAVFiles.metadata(at: remote, credentials: credentials), !entry.isDirectory else {
                throw NSFileProviderError(.noSuchItem)
            }
            let item = try makeItem(entry)
            job.identify(item)
            if let requestedVersion, requestedVersion.contentVersion != item.itemVersion.contentVersion {
                throw NSFileProviderError(.versionNoLongerAvailable)
            }
            let file = try destination()
            try await LocalCacheDownload.fetch(entry, credentials: credentials, to: file) { bytes, total in job.update(bytes, total) }
            temporary = file
            try Task.checkCancellation()
            guard let latest = try await DAVFiles.metadata(at: remote, credentials: credentials), !latest.isDirectory else {
                throw NSFileProviderError(.noSuchItem)
            }
            let verified = try makeItem(latest)
            guard verified.itemVersion.contentVersion == item.itemVersion.contentVersion else {
                throw NSFileProviderError(.versionNoLongerAvailable)
            }
            try Task.checkCancellation()
            job.finish()
            return (file, verified)
        } catch {
            if let temporary { try? FileManager.default.removeItem(at: temporary) }
            let failure: Error = Task.isCancelled ? CancellationError() : error
            let missing = (failure as NSError).domain == NSFileProviderErrorDomain &&
                (failure as NSError).code == NSFileProviderError.noSuchItem.rawValue
            job.finish(failure, retryKind: missing ? nil : "download")
            throw failure
        }
    }
}
