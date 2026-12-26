import FileProvider
import Foundation

extension DomainManager {
    static func refresh(account: String) async throws {
        guard let domain = try await domain(account), domain.userEnabled, let manager = NSFileProviderManager(for: domain) else { return }
        try await manager.signalErrorResolved(NSFileProviderError(.serverUnreachable))
        try await manager.signalEnumerator(for: .workingSet)
        try await manager.signalEnumerator(for: .rootContainer)
    }

    static func prune(account: String, maxAgeHours: Int, reserveGiB: Int) async throws {
        guard let domain = try await domain(account), domain.userEnabled, !domain.isDisconnected else { return }
        try await message(domain, timeout: 165) { proxy, done in
            if reserveGiB == 0 { proxy.maintainRetention(maxAgeHours: maxAgeHours, reply: done) }
            else { proxy.maintainRetention(maxAgeHours: maxAgeHours, reserveGiB: reserveGiB, reply: done) }
        }
    }

    static func diskUsage(account: String) async throws -> CacheDiskUsage? {
        guard let domain = try await domain(account), domain.userEnabled, !domain.isDisconnected else { return nil }
        let box = ActivityResponse()
        try await message(domain, timeout: 165) { proxy, done in
            proxy.cacheDiskUsage { data, error in
                if let data { box.set(data) }
                done(error)
            }
        }
        return try box.get().map { try JSONDecoder().decode(CacheDiskUsage.self, from: $0) }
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

    static func cancelDownload(account: String, id: UUID) async throws {
        guard let domain = try await domain(account), domain.userEnabled, !domain.isDisconnected else {
            throw CloudFailure(tr("访达位置当前不可用。"))
        }
        try await message(domain) { proxy, done in proxy.cancelDownload(identifier: id.uuidString, reply: done) }
    }

    static func conflictLocations(account: String, id: UUID) async throws -> ConflictLocations {
        try await providerResponse(account: account) { proxy, reply in
            proxy.conflictLocations(identifier: id.uuidString, reply: reply)
        }
    }

    static func checkUpload(account: String, id: UUID) async throws -> UploadCloudCheck {
        try await providerResponse(account: account) { proxy, reply in
            proxy.uploadCloudCheck(identifier: id.uuidString, reply: reply)
        }
    }

    static func uploadCopies(account: String, ids: [UUID], release: Bool) async throws -> [UploadCopyResult] {
        guard ids.count <= UploadCopyResult.limit else { throw CloudFailure(tr("已超过单次操作的文件数量。")) }
        let payload = try JSONEncoder().encode(ids)
        return try await providerResponse(account: account, timeout: release ? 7 * 24 * 3600 : 105) { proxy, reply in
            if release { proxy.verifyAndReleaseUploadCopies(request: payload, reply: reply) }
            else { proxy.uploadCopies(request: payload, release: false, reply: reply) }
        }
    }

    static func providerResponse<T: Decodable>(account: String, timeout: TimeInterval = 23,
                    send: @escaping (NativeProviderBootstrap, @escaping (Data?, String?) -> Void) -> Void) async throws -> T {
        guard let domain = try await domain(account), domain.userEnabled, !domain.isDisconnected else {
            throw CloudFailure(tr("访达位置当前不可用。"))
        }
        let box = ActivityResponse()
        try await message(domain, timeout: timeout) { proxy, done in
            send(proxy) { data, error in
                if let data { box.set(data) }
                done(error)
            }
        }
        guard let data = box.get() else { throw CloudFailure(tr("访达未返回本次操作结果。")) }
        return try JSONDecoder().decode(T.self, from: data)
    }
}

private final class ActivityResponse: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Data?
    func set(_ data: Data) { lock.withLock { bytes = data } }
    func get() -> Data? { lock.withLock { bytes } }
}
