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
    func protectedTrash(request: Data, reply: @escaping (Data?, String?) -> Void)
    func librarySnapshot(includeIndex: Bool, reply: @escaping (Data?, String?) -> Void)
    func runtimeBuild(reply: @escaping (Data?, String?) -> Void)
    func configure(endpoint: String, username: String, password: String, readOnly: Bool, reply: @escaping (String?) -> Void)
    func checkConfiguration(reply: @escaping (String?) -> Void)
    func pinSelection(ticket: String, reply: @escaping (Data?, String?) -> Void)
    func retentionAction(identifier: String, action: String, reply: @escaping (String?) -> Void)
    func maintainRetention(reply: @escaping (String?) -> Void)
    func maintainRetention(maxAgeHours: Int, reply: @escaping (String?) -> Void)
    func maintainRetention(maxAgeHours: Int, reserveGiB: Int, reply: @escaping (String?) -> Void)
    func offlineReadiness(refresh: Bool, reply: @escaping (Data?, String?) -> Void)
    func offlineTarget(folder: String, item: String, retry: Bool, reply: @escaping (String?) -> Void)
    func cacheTool(request: Data, reply: @escaping (Data?, String?) -> Void)
    func offlineLocal(refresh: Bool, reply: @escaping (Data?, String?) -> Void)
    func cacheDiskUsage(reply: @escaping (Data?, String?) -> Void)
    func transferActivity(reply: @escaping (Data?, String?) -> Void)
    func pendingChanges(failedUpload: String?, reply: @escaping (Data?, String?) -> Void)
    func reviewPriorChanges(request: Data, reply: @escaping (Data?, String?) -> Void)
    func verificationTarget(ticket: String, reply: @escaping (Data?, String?) -> Void)
    func uploadCloudCheck(identifier: String, reply: @escaping (Data?, String?) -> Void)
    func conflictLocations(identifier: String, reply: @escaping (Data?, String?) -> Void)
    func verifyAndReleaseUploadCopies(request: Data, reply: @escaping (Data?, String?) -> Void)
    func uploadCopies(request: Data, release: Bool, reply: @escaping (Data?, String?) -> Void)
    func cancelDownload(identifier: String, reply: @escaping (String?) -> Void)
    func revoke(reply: @escaping (String?) -> Void)
}

/// No filenames or paths leave the extension. Absence from the pending set
/// says nothing about the content of a file or whether an upload succeeded.
struct PendingReview: Codable, Equatable, Sendable {
    let inactive: Set<UUID>
    let pending: Int
    let uploading: Int
    let uploadErrors: Int
    let checkedAt: Date

    func valid(for requested: Set<UUID>) -> Bool {
        inactive.isSubset(of: requested) && pending >= 0 && (0...pending).contains(uploading)
            && (0...pending).contains(uploadErrors) && checkedAt.timeIntervalSinceReferenceDate.isFinite
    }
}

struct MochiBuild: Codable, Equatable, Sendable {
    let version: String
    let build: String
    let bundleURL: URL
    var reportedBySystem: Bool?

    init?(info: [String: Any]?, url: URL) {
        guard let version = info?["CFBundleShortVersionString"] as? String, !version.isEmpty,
              let build = info?["CFBundleVersion"] as? String, !build.isEmpty else { return nil }
        self.version = version
        self.build = build
        self.bundleURL = url.standardizedFileURL
    }

    var label: String { "v\(version) · 构建 \(build)" }
    func sameRelease(as other: Self) -> Bool { version == other.version && build == other.build }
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
