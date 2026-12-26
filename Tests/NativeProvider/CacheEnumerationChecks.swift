import FileProvider
import Foundation

private final class Entry: NSObject, NSFileProviderItem {
    let itemIdentifier: NSFileProviderItemIdentifier
    var parentItemIdentifier: NSFileProviderItemIdentifier { .rootContainer }
    var filename: String { itemIdentifier.rawValue }
    init(_ text: String) { itemIdentifier = .init(text) }
}

private final class Pages: NSObject, NSFileProviderEnumerator {
    enum Mode { case complete, loop, hang, emptyLoop, failed }
    let mode: Mode
    init(_ mode: Mode) { self.mode = mode }
    var invalidations = 0
    func invalidate() { invalidations += 1 }
    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        if mode == .hang { return }
        if mode == .emptyLoop { observer.finishEnumerating(upTo: page); return }
        if mode == .failed { observer.finishEnumeratingWithError(NSFileProviderError(.providerNotFound)); return }
        if page.rawValue.isEmpty {
            observer.didEnumerate([Entry("a")])
            observer.finishEnumerating(upTo: mode == .loop ? page : NSFileProviderPage(Data([99])))
        } else {
            precondition(page.rawValue == Data([99]))
            observer.didEnumerate([Entry("b")])
            observer.finishEnumerating(upTo: nil)
        }
    }
}

private final class Capped: NSObject, NSFileProviderPendingSetEnumerator {
    var domainVersion: NSFileProviderDomainVersion? { nil }
    var refreshInterval: TimeInterval { 60 }
    var isMaximumSizeReached: Bool { true }
    var invalidations = 0
    func invalidate() { invalidations += 1 }
    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        observer.finishEnumerating(upTo: nil)
    }
}

@main enum CacheEnumerationChecks {
    static func main() async throws {
        let gathered = try await SystemSetPage.all(from: Pages(.complete))
        precondition(gathered.map(\.filename) == ["a", "b"])
        do {
            _ = try await SystemSetPage.all(from: Pages(.loop))
            preconditionFailure("Repeated page cookie accepted")
        } catch let error as NSError {
            precondition(error.domain == NSFileProviderErrorDomain && error.code == NSFileProviderError.pageExpired.rawValue)
        }
        let stalled = Task { try await SystemSetPage.all(from: Pages(.hang)) }
        try await Task.sleep(for: .milliseconds(25))
        stalled.cancel()
        do {
            _ = try await stalled.value
            preconditionFailure("Cancelled scan succeeded")
        } catch is CancellationError {}
        let capped = Capped()
        let incomplete = Capped()
        do {
            _ = try await SystemSetPage.completePendingSet(incomplete)
            preconditionFailure("Capped pending set accepted for review")
        } catch let error as NSError {
            precondition(error.code == NSFileProviderError.pageExpired.rawValue && incomplete.invalidations == 1)
        }
        do {
            _ = try await SystemSetPage.pendingUpload(nil, enumerator: capped)
            preconditionFailure("Capped empty set was accepted")
        } catch let error as NSError {
            precondition(error.code == NSFileProviderError.pageExpired.rawValue && capped.invalidations == 1)
        }
        for mode in [Pages.Mode.emptyLoop, .failed, .hang] {
            let pages = Pages(mode)
            let scan = Task { try await SystemSetPage.pendingUpload(nil, enumerator: pages) }
            if mode == .hang {
                try await Task.sleep(for: .milliseconds(35))
                scan.cancel()
            }
            do {
                _ = try await scan.value
                preconditionFailure("Invalid pending set accepted")
            } catch {
                switch mode {
                case .failed: precondition((error as NSError).code == NSFileProviderError.providerNotFound.rawValue)
                case .emptyLoop: precondition((error as NSError).code == NSFileProviderError.pageExpired.rawValue)
                case .hang: precondition(error is CancellationError)
                default: preconditionFailure()
                }
            }
            precondition(pages.invalidations == 1)
        }
        print("Pending changes: no false idle for capped scans, loops, provider errors or cancellation.")
        print("Finder materialized/pending pagination, repeated-cookie refusal and scan cancellation passed")
    }
}
