import FileProvider
import Foundation
import CryptoKit
import UniformTypeIdentifiers

/// Enumerate the system's materialized or pending set. An empty page is the required starting cookie.
final class SystemSetPage: NSObject, NSFileProviderEnumerationObserver, @unchecked Sendable {
    typealias Page = ([NSFileProviderItem], NSFileProviderPage?)
    private let lock = NSLock()
    private var items: [NSFileProviderItem] = []
    private var continuation: CheckedContinuation<Page, Error>?
    private var ended = false

    func didEnumerate(_ updatedItems: [NSFileProviderItem]) {
        lock.withLock { if !ended { items.append(contentsOf: updatedItems) } }
    }
    func finishEnumerating(upTo nextPage: NSFileProviderPage?) {
        finish { .success(($0, nextPage)) }
    }
    func finishEnumeratingWithError(_ error: Error) { finish { _ in .failure(error) } }

    private func finish(_ result: ([NSFileProviderItem]) -> Result<Page, Error>) {
        lock.lock()
        guard !ended else { lock.unlock(); return }
        ended = true
        let waiter = continuation
        continuation = nil
        let response = result(items)
        items.removeAll()
        lock.unlock()
        waiter?.resume(with: response)
    }

    private func read(_ enumerator: NSFileProviderEnumerator, cookie: NSFileProviderPage) async throws -> Page {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter in
                lock.lock()
                guard !ended else { lock.unlock(); waiter.resume(throwing: CancellationError()); return }
                continuation = waiter
                lock.unlock()
                enumerator.enumerateItems(for: self, startingAt: cookie)
            }
        } onCancel: { self.finishEnumeratingWithError(CancellationError()) }
    }

    static func all(from enumerator: NSFileProviderEnumerator) async throws -> [NSFileProviderItem] {
        var page: NSFileProviderPage? = NSFileProviderPage(Data())
        var rows: [NSFileProviderItem] = []
        var visited = Set<Data>()
        while let cookie = page {
            try Task.checkCancellation()
            guard visited.insert(cookie.rawValue).inserted else { throw NSFileProviderError(.pageExpired) }
            let result = try await SystemSetPage().read(enumerator, cookie: cookie)
            rows += result.0
            page = result.1
        }
        return rows
    }

    /// A nil target includes any pending change, including directory operations.
    /// A concrete target is eligible for a manual retry only if File Provider
    /// reports that exact regular file as a failed, no longer active upload.
    static func pendingUpload(_ target: NSFileProviderItemIdentifier?,
                              enumerator: NSFileProviderEnumerator) async throws -> Bool {
        defer { enumerator.invalidate() }
        var page: NSFileProviderPage? = NSFileProviderPage(Data())
        var visited = Set<Data>()
        while let cookie = page {
            try Task.checkCancellation()
            guard visited.insert(cookie.rawValue).inserted else { throw NSFileProviderError(.pageExpired) }
            let (rows, next) = try await SystemSetPage().read(enumerator, cookie: cookie)
            try Task.checkCancellation()
            if rows.contains(where: { item in
                guard let target else { return true }
                let error: Error? = item.uploadingError ?? nil
                return item.itemIdentifier == target && item.parentItemIdentifier != .trashContainer &&
                    item.contentType?.conforms(to: .directory) == false && error != nil && item.isUploading != true
            }) { return true }
            page = next
        }
        if (enumerator as? NSFileProviderPendingSetEnumerator)?.isMaximumSizeReached == true {
            throw NSFileProviderError(.pageExpired)
        }
        return false
    }

    static func completePendingItems(_ enumerator: NSFileProviderPendingSetEnumerator) async throws -> [NSFileProviderItem] {
        defer { enumerator.invalidate() }
        let items = try await all(from: enumerator)
        try Task.checkCancellation()
        guard !enumerator.isMaximumSizeReached else { throw NSFileProviderError(.pageExpired) }
        return items
    }

    static func completePendingSet(_ enumerator: NSFileProviderPendingSetEnumerator) async throws -> PendingMembership {
        try await PendingMembership(completePendingItems(enumerator))
    }
}

/// Only for classifying old notes. Detachment always requires a separate,
/// fresh, globally empty check. Do not use this to infer successful transfers.
struct PendingMembership {
    private struct Sibling: Hashable {
        let parent: String
        let name: String
        init(_ parent: String, _ name: String) {
            self.parent = parent
            self.name = name.precomposedStringWithCanonicalMapping
                .folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        }
    }
    private var items = Set<String>()
    private var parents = Set<String>()
    private var siblings = Set<Sibling>()
    private(set) var uploading = 0
    private(set) var errors = 0
    let count: Int
    /// Detect replacement at a constant queue size. Length prefixes keep
    /// e.g. ["ab", "c"] distinct from ["a", "bc"] without exporting IDs.
    var membershipStamp: String? {
        guard !items.isEmpty else { return nil }
        var digest = SHA256()
        for id in items.sorted() {
            var length = UInt64(id.utf8.count).bigEndian
            withUnsafeBytes(of: &length) { digest.update(bufferPointer: $0) }
            digest.update(data: Data(id.utf8))
        }
        return digest.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
    }
    init(_ rows: [NSFileProviderItem]) {
        count = rows.count
        for row in rows {
            let parent = row.parentItemIdentifier.rawValue
            items.insert(row.itemIdentifier.rawValue)
            parents.insert(parent)
            siblings.insert(Sibling(parent, row.filename))
            if row.isUploading == true { uploading += 1 }
            if (row.uploadingError ?? nil) != nil { errors += 1 }
        }
    }
    func excludes(item: String, parent: String, name: String) -> Bool {
        guard !item.isEmpty, !parent.isEmpty, !name.isEmpty, !name.contains("/"),
              item != parent, item != NSFileProviderItemIdentifier.rootContainer.rawValue else { return false }
        return !items.contains(item) && !items.contains(parent) && !parents.contains(item)
            && !siblings.contains(Sibling(parent, name))
    }
}
