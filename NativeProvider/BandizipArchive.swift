import FileProvider
import Foundation

extension BandizipArchive {
    func run(_ items: [NSFileProviderItemIdentifier], in domain: NSFileProviderDomain, index: NativeProviderIndex) async throws {
        guard !items.isEmpty, let manager = NSFileProviderManager(for: domain) else {
            throw CocoaError(.featureUnsupported)
        }
        var paths: [String] = []
        for id in items {
            try Task.checkCancellation()
            guard id != .rootContainer, id != .trashContainer, id != .workingSet,
                  let cached = try index.cachedEntry(for: id) else { throw NSFileProviderError(.noSuchItem) }
            if self == .extract && cached.entry.isDirectory { throw CocoaError(.featureUnsupported) }
            paths.append(try await manager.getUserVisibleURL(for: id).path)
        }
        try Task.checkCancellation()

        let connection = NSXPCConnection(serviceName: BandizipArchive.serviceName)
        let service = Bundle.main.bundleURL.appendingPathComponent("Contents/XPCServices/ArchiveLaunch.xpc")
        try ProviderBridge.restrict(connection, to: service)
        connection.remoteObjectInterface = NSXPCInterface(with: BandizipLauncher.self)
        connection.resume()
        defer { connection.invalidate() }
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            guard let launcher = connection.remoteObjectProxyWithErrorHandler({ reply.resume(throwing: $0) }) as? BandizipLauncher else {
                reply.resume(throwing: CocoaError(.featureUnsupported))
                return
            }
            launcher.launch(rawValue, paths: paths) { error in
                if let error { reply.resume(throwing: error) }
                else { reply.resume() }
            }
        }
    }
}
