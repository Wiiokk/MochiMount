import FileProvider
import Foundation
import Security

enum FinderCacheRetention {
    static let defaultHours = 24
    static let supportedHours = [24, 72, 168, 720]

    static func validated(_ hours: Int?) -> Int {
        guard let hours, supportedHours.contains(hours) else { return defaultHours }
        return hours
    }

    static func cutoff(at now: Date, maxAgeHours: Int) -> Date {
        now.addingTimeInterval(-TimeInterval(validated(maxAgeHours)) * 3600)
    }
}

@objc(KCloudProviderBootstrap)
protocol NativeProviderBootstrap {
    func configure(endpoint: String, username: String, password: String, readOnly: Bool, reply: @escaping (String?) -> Void)
    func checkConfiguration(reply: @escaping (String?) -> Void)
    func retentionAction(identifier: String, action: String, reply: @escaping (String?) -> Void)
    func maintainRetention(reply: @escaping (String?) -> Void)
    func maintainRetention(maxAgeHours: Int, reply: @escaping (String?) -> Void)
    func maintainRetention(maxAgeHours: Int, reserveGiB: Int, reply: @escaping (String?) -> Void)
    func cacheDiskUsage(reply: @escaping (Data?, String?) -> Void)
    func transferActivity(reply: @escaping (Data?, String?) -> Void)
    func uploadCloudCheck(identifier: String, reply: @escaping (Data?, String?) -> Void)
    func uploadCopies(request: Data, release: Bool, reply: @escaping (Data?, String?) -> Void)
    func cancelDownload(identifier: String, reply: @escaping (String?) -> Void)
    func revoke(reply: @escaping (String?) -> Void)
}

enum ProviderBridge {
    static let service = NSFileProviderServiceName("app.kcloudplus.desktop.provider.bootstrap.v1")

    /// Pin the peer to the designated requirement of the matching embedded extension or its containing app.
    static func restrict(_ connection: NSXPCConnection, to bundle: URL) throws {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        var description: CFString?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, [], &description) == errSecSuccess, let description else {
            throw NSError(domain: "KCloudProvider", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法确认本机扩展的代码签名。"])
        }
        connection.setCodeSigningRequirement(description as String)
    }
}
