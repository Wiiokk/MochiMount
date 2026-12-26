import Foundation
import FileProvider

extension ProviderService {
    func librarySnapshot(includeIndex: Bool, reply: @escaping (Data?, String?) -> Void) {
        let account = domain.identifier.rawValue
        let work = Task.detached(priority: .utility) { [domain] in
            do {
                var result = LibrarySnapshot(traffic: TrafficMeter.read(account))
                let login = try NativeProviderVault.read(domain: account)
                result.pendingRecovery = try? ProviderRecovery.recordCount(.init(endpoint: login.endpoint, username: login.username,
                                                                                password: login.password, connectionID: account))
                if includeIndex {
                    let index = NativeProviderIndex(account: account)
                    var pending: Set<String>?
                    var downloaded: Set<String>?
                    if let manager = NSFileProviderManager(for: domain) {
                        let waiting = manager.enumeratorForPendingItems()
                        defer { waiting.invalidate() }
                        if let list = try? await SystemSetPage.all(from: waiting), !waiting.isMaximumSizeReached {
                            pending = Set(list.map { $0.itemIdentifier.rawValue })
                        }
                        let available = manager.enumeratorForMaterializedItems()
                        defer { available.invalidate() }
                        if let list = try? await SystemSetPage.all(from: available) {
                            downloaded = Set(list.filter { $0.isDownloaded == true }.map { $0.itemIdentifier.rawValue })
                        }
                    }
                    let pins = try? NativeRetentionStore(account: account).readinessPins(includeFiles: true)
                    var inherited = Set<String>()
                    for pin in pins ?? [] where pin.isDirectory != false {
                        if let url = try? index.url(for: .init(pin.identifier), endpoint: login.endpoint) {
                            inherited.insert(url.pathComponents.dropFirst(login.endpoint.pathComponents.count).joined(separator:"/"))
                        }
                    }
                    let permanent = pins.map { Set($0.map(\.identifier)) }
                    var remaining = 4_000_000
                    var cursor = ""
                    let encoder = JSONEncoder()
                    pages: while true {
                        try Task.checkCancellation()
                        let page = try index.searchPage(after: cursor)
                        guard let end = page.last else { break }
                        for (id, path, entry) in page {
                            let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
                            var hit = IndexHit(parts: parts, directory: entry.isDirectory, size: entry.size, modified: entry.modifiedAt)
                            guard hit.visible else { continue }
                            hit.finderID = id
                            hit.pending = pending?.contains(id)
                            hit.downloaded = downloaded?.contains(id)
                            hit.etag = entry.etag
                            hit.held = permanent?.contains(id)
                            if !inherited.isEmpty, hit.held == false {
                                var parent = ""
                                for part in parts.dropLast() {
                                    parent += (parent.isEmpty ? "" : "/") + part
                                    if inherited.contains(parent) { hit.held = true; break }
                                }
                            }
                            remaining -= (try encoder.encode(hit)).count + 1
                            if remaining < 0 || result.rows.count >= 20_000 { result.truncated = true; break pages }
                            result.rows.append(hit)
                        }
                        cursor = end.1
                        if page.count < 256 { break }
                    }
                }
                reply(try JSONEncoder().encode(result), nil)
            } catch { reply(nil, tr("无法读取本机访达索引。")) }
        }
        NSXPCConnection.current()?.invalidationHandler = { work.cancel() }
    }
}
