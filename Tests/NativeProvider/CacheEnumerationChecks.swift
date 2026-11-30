import FileProvider
import Foundation

private final class Entry: NSObject, NSFileProviderItem {
    let itemIdentifier: NSFileProviderItemIdentifier
    var parentItemIdentifier: NSFileProviderItemIdentifier { .rootContainer }
    var filename: String { itemIdentifier.rawValue }
    init(_ text: String) { itemIdentifier = .init(text) }
}

private final class Pages: NSObject, NSFileProviderEnumerator {
    enum Mode { case complete, loop, hang }
    let mode: Mode
    init(_ mode: Mode) { self.mode = mode }
    func invalidate() {}
    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        if mode == .hang { return }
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
        print("Finder materialized/pending pagination, repeated-cookie refusal and scan cancellation passed")
    }
}
