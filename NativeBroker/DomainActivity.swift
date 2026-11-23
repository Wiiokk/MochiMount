import FileProvider
import Foundation

extension DomainManager {
    static func refresh(account: String) async throws {
        guard let domain = try await domain(account), domain.userEnabled, let manager = NSFileProviderManager(for: domain) else { return }
        try await manager.signalErrorResolved(NSFileProviderError(.serverUnreachable))
        try await manager.signalEnumerator(for: .workingSet)
        try await manager.signalEnumerator(for: .rootContainer)
    }

    static func prune(account: String, maxAgeHours: Int) async throws {
        guard let domain = try await domain(account), domain.userEnabled, !domain.isDisconnected else { return }
        try await message(domain) { proxy, done in proxy.maintainRetention(maxAgeHours: maxAgeHours, reply: done) }
    }

    static func activity(account: String) async throws -> Data? {
        guard let domain = try await domain(account), domain.userEnabled, !domain.isDisconnected else { return nil }
        let box = ActivityResponse()
        try await message(domain) { proxy, done in
            proxy.transferActivity { data, error in
                if let data { box.set(data) }
                done(error)
            }
        }
        return box.get()
    }
}

private final class ActivityResponse: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Data?
    func set(_ data: Data) { lock.withLock { bytes = data } }
    func get() -> Data? { lock.withLock { bytes } }
}
