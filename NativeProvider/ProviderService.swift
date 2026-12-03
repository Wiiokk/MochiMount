import Foundation
import FileProvider

final class ProviderService: NSObject, NSFileProviderServiceSource, NSXPCListenerDelegate, NativeProviderBootstrap {
    let domain: NSFileProviderDomain
    private let listener = NSXPCListener.anonymous()
    // FileProvider exposes this management channel only to processes authorized to manage this domain.
    let isRestricted = true
    let serviceName = ProviderBridge.service

    init(_ domain: NSFileProviderDomain) {
        self.domain = domain
        super.init()
        listener.delegate = self
        listener.resume()
    }
    func makeListenerEndpoint() throws -> NSXPCListenerEndpoint { listener.endpoint }
    func runtimeBuild(reply: @escaping (Data?, String?) -> Void) {
        guard let current = MochiBuild(info: Bundle.main.infoDictionary, url: Bundle.main.bundleURL),
              let data = try? JSONEncoder().encode(current) else {
            reply(nil, "无法读取当前访达扩展版本。")
            return
        }
        reply(data, nil)
    }
    func invalidate() { listener.invalidate() }
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == geteuid() else { return false }
        connection.exportedInterface = NSXPCInterface(with: NativeProviderBootstrap.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }
    func checkConfiguration(reply: @escaping (String?) -> Void) {
        do { _ = try NativeProviderVault.read(domain: domain.identifier.rawValue); reply(nil) }
        catch { reply(error.localizedDescription) }
    }
    func configure(endpoint: String, username: String, password: String, readOnly: Bool, reply: @escaping (String?) -> Void) {
        do {
            guard let url = URL(string:endpoint), !username.isEmpty, !password.isEmpty else { throw DAVProbeError.invalidCredentials }
            try DAVProbe.validateEndpoint(url)
            try NativeProviderVault.write(.init(endpoint:url, username:username, password:password, readOnly:readOnly),
                                          domain:domain.identifier.rawValue)
            reply(nil)
        } catch { reply("无法保存访达位置的钥匙串凭据。\((error as NSError).code)") }
    }
    func revoke(reply: @escaping (String?) -> Void) {
        do {
            try NativeProviderVault.remove(domain:domain.identifier.rawValue)
            Task { await ProviderOfflineReadiness.shared.invalidate(domain); reply(nil) }
        }
        catch { reply("无法撤销访达位置的钥匙串授权。\((error as NSError).code)") }
    }

    func cancelDownload(identifier: String, reply: @escaping (String?) -> Void) {
        guard let id = UUID(uuidString: identifier), ProviderActivity.shared.cancelDownload(domain, id: id) else {
            reply("这次下载已结束，或已不在运行中。")
            return
        }
        reply(nil)
    }
}
