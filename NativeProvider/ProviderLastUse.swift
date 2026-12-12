import FileProvider
import Foundation

/// Opening a downloaded file can change its last-used date without editing its contents.
/// Acknowledge that machine-local change without making it wait for DAV write access.
enum ProviderLastUse {
    static func acknowledge(_ change: NSFileProviderItem, base: NSFileProviderItemVersion?,
                            domain: NSFileProviderDomain, index: NativeProviderIndex, readOnly: Bool) throws -> ProviderItem? {
        let id = change.itemIdentifier
        guard let node = try index.cachedEntry(for: id) else { return nil }
        func item() throws -> ProviderItem {
            try ProviderItem(id: id, parent: node.parent, entry: node.entry, domain: domain, readOnly: readOnly)
        }
        if let base {
            let prior = try item()
            guard prior.itemVersion.contentVersion == base.contentVersion,
                  prior.itemVersion.metadataVersion == base.metadataVersion else { throw NSFileProviderError(.cannotSynchronize) }
        }
        try ProviderLocalMetadata.update(change, fields: .lastUsedDate, domain: domain, identifier: id)
        NativeRetentionStore(account: domain.identifier.rawValue).recordAccess(id)
        return try item()
    }
}
