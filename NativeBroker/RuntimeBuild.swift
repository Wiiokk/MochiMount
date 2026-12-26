import FileProvider
import Foundation

extension DomainManager {
    static func runtimeBuild(account: String) async throws -> MochiBuild? {
        do {
            guard let domain = try await domain(account), domain.userEnabled, !domain.isDisconnected else { return nil }
            let build: MochiBuild = try await providerResponse(account: account) { proxy, finish in
                proxy.runtimeBuild(reply: finish)
            }
            return build
        } catch let error as NSError {
            // File Provider can refuse the XPC connection when another copy owns the
            // domain. In that case the system itself can identify the older bundle.
            let errors = [error, error.userInfo[NSUnderlyingErrorKey] as? NSError].compactMap { $0 }
            for problem in errors where problem.domain == NSFileProviderErrorDomain {
                if problem.code == NSFileProviderError.olderExtensionVersionRunning.rawValue {
                    let url = (problem.userInfo[NSFilePathErrorKey] as? String).map { URL(fileURLWithPath: $0) }
                        ?? problem.userInfo[NSFilePathErrorKey] as? URL
                    if let url, let build = registeredBuild(at: url) { return build }
                    throw CloudFailure(tr("macOS 正在使用较旧的访达扩展，系统未提供可核实的构建信息。请等传输结束后退出各副本，再从「应用程序」打开要使用的版本。"))
                }
                if problem.code == NSFileProviderError.newerExtensionVersionFound.rawValue {
                    throw CloudFailure(tr("macOS 已登记较新的访达扩展。请等传输结束后退出当前旧版，再从「应用程序」打开新版。"))
                }
            }
            throw error
        }
    }

    private static func registeredBuild(at url: URL) -> MochiBuild? {
        guard url.isFileURL else { return nil }
        let identifier = "app.kcloudplus.desktop.location.provider"
        var location = url.standardizedFileURL
        while location.path != "/" {
            let candidates: [URL]
            switch location.pathExtension {
            case "appex": candidates = [location]
            case "app": candidates = [
                location.appendingPathComponent("Contents/PlugIns/KCloudProvider.appex"),
                location.appendingPathComponent("Contents/Library/LoginItems/123云盘.app/Contents/PlugIns/KCloudProvider.appex")
            ]
            default: candidates = []
            }
            for candidate in candidates {
                guard let bundle = Bundle(url: candidate), bundle.bundleIdentifier == identifier,
                      var build = MochiBuild(info: bundle.infoDictionary, url: candidate) else { continue }
                build.reportedBySystem = true
                return build
            }
            location.deleteLastPathComponent()
        }
        return nil
    }
}
