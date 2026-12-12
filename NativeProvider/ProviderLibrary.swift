import Foundation
import FileProvider

extension ProviderService {
    func librarySnapshot(includeIndex: Bool, reply: @escaping (Data?, String?) -> Void) {
        let account = domain.identifier.rawValue
        let work = Task.detached(priority: .utility) {
            do {
                var result = LibrarySnapshot(traffic: TrafficMeter.read(account))
                let login = try NativeProviderVault.read(domain: account)
                result.pendingRecovery = try? ProviderRecovery.recordCount(.init(endpoint: login.endpoint, username: login.username,
                                                                                password: login.password, connectionID: account))
                if includeIndex {
                    let all = try NativeProviderIndex(account: account).known(endpoint: login.endpoint)
                    var remaining = 4_000_000
                    for (_, _, entry) in all {
                        try Task.checkCancellation()
                        try DAVFiles.validateTarget(entry.url, under: login.endpoint)
                        let hit = IndexHit(parts: Array(entry.url.pathComponents.dropFirst(login.endpoint.pathComponents.count)),
                                           directory: entry.isDirectory, size: entry.size, modified: entry.modifiedAt)
                        guard hit.visible else { continue }
                        remaining -= (try JSONEncoder().encode(hit)).count + 1
                        if remaining < 0 || result.rows.count >= 20000 { result.truncated = true; break }
                        result.rows.append(hit)
                    }
                }
                reply(try JSONEncoder().encode(result), nil)
            } catch { reply(nil, "无法读取本机访达索引。") }
        }
        NSXPCConnection.current()?.invalidationHandler = { work.cancel() }
    }
}
