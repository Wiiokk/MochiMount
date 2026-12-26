import CryptoKit
import FileProvider
import Foundation

@MainActor
enum DomainManager {
    static func identifier(_ account: String) -> NSFileProviderDomainIdentifier {
        let hash = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
        return NSFileProviderDomainIdentifier("kcloud-drive-" + hash)
    }

    static func domain(_ account: String) async throws -> NSFileProviderDomain? {
        try await NSFileProviderManager.domains().first { $0.identifier == identifier(account) }
    }

    static func state(account: String) async throws -> (root: URL?, enabled: Bool) {
        guard let domain = try await domain(account), let manager = NSFileProviderManager(for: domain) else { return (nil, false) }
        return (try await manager.getUserVisibleURL(for: .rootContainer), domain.userEnabled && !domain.isDisconnected)
    }

    static func enable(account: String, endpoint: URL) async throws -> URL {
        try DAVProbe.validateEndpoint(endpoint)
        guard Bundle.main.builtInPlugInsURL.map({ FileManager.default.fileExists(atPath: $0.appendingPathComponent("KCloudProvider.appex").path) }) == true else {
            throw CloudFailure(tr("此构建未包含访达位置扩展，请打开完整的 MochiMount 应用。"))
        }
        let id = identifier(account)
        UserDefaults.standard.set(endpoint.absoluteString, forKey: id.rawValue + ".endpoint")
        let requested = NSFileProviderDomain(identifier: id, displayName: "123云盘")
        // A fresh install can launch the UI just before PlugInKit finishes discovering
        // its embedded extension. Only retry that specific transient registration error.
        let delays: [Duration] = [.milliseconds(100), .milliseconds(300), .seconds(1)]
        for attempt in 0...delays.count {
            do {
                try await NSFileProviderManager.add(requested)
                break
            } catch let error as NSError {
                guard attempt < delays.count, error.domain == NSFileProviderErrorDomain,
                      error.code == NSFileProviderError.providerNotFound.rawValue else { throw error }
                try await Task.sleep(for: delays[attempt])
            }
        }
        let now = try await state(account: account)
        guard let root = now.root else { throw CloudFailure(tr("系统未能创建访达位置。")) }
        return root
    }

    static func configured(account: String) async throws -> Bool {
        guard let domain = try await domain(account), domain.userEnabled else { return false }
        do {
            try await message(domain) { proxy, done in proxy.checkConfiguration(reply: done) }
            return true
        } catch { return false }
    }

    static func configure(account: String, username: String, password: String, readOnly: Bool = false) async throws {
        let id = identifier(account)
        guard let url = UserDefaults.standard.string(forKey: id.rawValue + ".endpoint"),
              let endpoint = URL(string: url) else { throw CloudFailure(tr("请重新创建此账号的访达位置。")) }
        try DAVProbe.validateEndpoint(endpoint)
        guard let domain = try await domain(account), domain.userEnabled else {
            throw CloudFailure(tr("请先在访达中打开此位置，并点按“启用”。"))
        }
        try await message(domain) { proxy, done in
            proxy.configure(endpoint: url, username: username, password: password, readOnly: readOnly, reply: done)
        }
        UserDefaults.standard.set(true, forKey: id.rawValue + ".configured")
        if let manager = NSFileProviderManager(for: domain) {
            // macOS separately throttles failed reads and writes until the authentication error is resolved.
            try? await manager.signalErrorResolved(NSFileProviderError(.notAuthenticated))
            try await manager.signalEnumerator(for: .workingSet)
            try await manager.signalEnumerator(for: .rootContainer)
        }
    }

    static func disable(account: String) async throws {
        guard let domain = try await domain(account) else { return }
        let prefix = domain.identifier.rawValue
        if domain.userEnabled || UserDefaults.standard.bool(forKey: prefix + ".configured") {
            if domain.userEnabled {
                // Do not revoke until the running File Provider confirmed its
                // pending set was completely enumerated and empty.
                let empty: Bool
                do { empty = try await pendingSetEmpty(account: account) }
                catch { throw CloudFailure(tr("暂时无法核实访达待同步项目，已保留连接。")) }
                guard empty else { throw CloudFailure(tr("访达仍有未同步的改动，已保留连接。请核对同步问题和访达中的文件状态。")) }
                try Task.checkCancellation()
                try await message(domain) { proxy, done in proxy.revoke(reply: done) }
            } else {
                do {
                    try NativeProviderVault.remove(domain: domain.identifier.rawValue)
                } catch {
                    throw CloudFailure(tr("系统未允许撤销此访达位置的授权。请先在访达重新启用“123云盘”，然后重试移除连接。"))
                }
            }
            UserDefaults.standard.removeObject(forKey: prefix + ".configured")
        }
        _ = try await NSFileProviderManager.remove(domain, mode: .preserveDirtyUserData)
        UserDefaults.standard.removeObject(forKey: prefix + ".endpoint")
    }

    static func message(_ domain: NSFileProviderDomain, timeout: TimeInterval = 12,
                                send: @escaping (NativeProviderBootstrap, @escaping (String?) -> Void) -> Void) async throws {
        guard let manager = NSFileProviderManager(for: domain), let plugins = Bundle.main.builtInPlugInsURL else {
            throw CloudFailure(tr("无法找到此访达位置。"))
        }
        guard let service = try await manager.service(named: ProviderBridge.service, for: .rootContainer) else { throw CloudFailure(tr("扩展尚未提供配置服务。")) }
        let connection = try await service.fileProviderConnection()
        try ProviderBridge.restrict(connection, to: plugins.appendingPathComponent("KCloudProvider.appex"))
        connection.remoteObjectInterface = NSXPCInterface(with: NativeProviderBootstrap.self)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let result = BootstrapReply(connection, continuation)
            connection.interruptionHandler = { result.finish(CloudFailure(tr("访达位置配置连接中断。"))) }
            connection.invalidationHandler = { result.finish(CloudFailure(tr("访达位置配置连接已失效。"))) }
            connection.resume()
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
                result.finish(CloudFailure(tr("系统未能验证访达位置的配置连接。")))
            }) as? NativeProviderBootstrap else { result.finish(CloudFailure(tr("无法连接访达位置。"))); return }
            send(proxy) { message in result.finish(message.map(CloudFailure.init)) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { result.finish(CloudFailure(tr("访达位置配置超时，请稍后重试。"))) }
        }
    }
}

private final class BootstrapReply: @unchecked Sendable {
    private let lock = NSLock()
    private var connection: NSXPCConnection?
    private var continuation: CheckedContinuation<Void, Error>?
    init(_ connection: NSXPCConnection, _ continuation: CheckedContinuation<Void, Error>) {
        self.connection = connection
        self.continuation = continuation
    }
    func finish(_ error: Error?) {
        lock.lock()
        let pending = continuation
        continuation = nil
        // Release the XPC connection on the first completion, even if its
        // timeout closure is still pending in this long-lived status helper.
        let completedConnection = connection
        connection = nil
        lock.unlock()
        guard let pending else { return }
        completedConnection?.invalidate()
        if let error { pending.resume(throwing: error) } else { pending.resume() }
    }
}
