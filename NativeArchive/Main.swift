import AppKit
import Foundation
import Security

private enum BandizipInstallation {
    static func application() -> URL? {
        let locations = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        ]
        let editions = [
            ("Bandizip365.app", "com.bandisoft.mac.bandizip365"),
            ("Bandizip.app", "com.bandisoft.mac.bandizip")
        ]
        for location in locations {
            for (name, identifier) in editions {
                let candidate = location.appendingPathComponent(name, isDirectory: true)
                if accepts(candidate, identifier: identifier) { return candidate }
            }
        }
        return nil
    }

    static func accepts(_ candidate: URL, identifier: String) -> Bool {
        guard candidate.resolvingSymlinksInPath().path == candidate.path,
              Bundle(url: candidate)?.bundleIdentifier == identifier else { return false }
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let rule = "identifier \"\(identifier)\"" as CFString
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        guard SecStaticCodeCreateWithPath(candidate as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule, [], &requirement) == errSecSuccess, let requirement else { return false }
        return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
    }
}

@main
final class ArchiveLaunch: NSObject, NSXPCListenerDelegate, BandizipLauncher {
    static func main() {
        let listener = NSXPCListener.service()
        let delegate = ArchiveLaunch()
        listener.delegate = delegate
        withExtendedLifetime(delegate) { listener.resume() }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let provider = Bundle.main.bundleURL.deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        guard (try? ProviderBridge.restrict(connection, to: provider)) != nil else { return false }
        connection.exportedInterface = NSXPCInterface(with: BandizipLauncher.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func launch(_ action: String, paths: [String], reply: @escaping (NSError?) -> Void) {
        Task { @MainActor in
            do {
                try await open(action, paths: paths)
                reply(nil)
            } catch {
                reply(error as NSError)
            }
        }
    }

    @MainActor private func open(_ action: String, paths: [String]) async throws {
        let cloudRoot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/CloudStorage", isDirectory: true).resolvingSymlinksInPath().pathComponents
        guard let operation = BandizipArchive(rawValue: action), !paths.isEmpty,
              paths.allSatisfy({ path in
                  guard path.hasPrefix("/") else { return false }
                  let components = URL(fileURLWithPath: path).resolvingSymlinksInPath().pathComponents
                  return components.count > cloudRoot.count + 1 && components.starts(with: cloudRoot)
              }) else { throw CocoaError(.fileReadNoPermission) }
        let workspace = NSWorkspace.shared
        guard let application = BandizipInstallation.application() else {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError,
                          userInfo: [NSLocalizedDescriptionKey: tr("请将签名有效的 Bandizip.app 或 Bandizip365.app 安装到系统或个人的「应用程序」目录。")])
        }
        // Prevent a known space shortfall before Bandizip materializes placeholders.
        // The expanded size of an encrypted archive is unknown until Bandizip reads it.
        var incoming: Int64 = 0
        var free: Int64?
        for path in Set(paths) {
            let source = URL(fileURLWithPath: path)
            let parent = source.deletingLastPathComponent()
            guard FileManager.default.isWritableFile(atPath: parent.path) else {
                throw CocoaError(.fileWriteNoPermission)
            }
            if let bytes = try? parent.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity {
                free = min(free ?? .max, Int64(bytes))
            }
            var info = stat()
            if lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_flags & UInt32(SF_DATALESS) != 0 {
                let sum = incoming.addingReportingOverflow(max(0, info.st_size))
                incoming = sum.overflow ? .max : sum.partialValue
            }
        }
        if let free, free <= incoming {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError,
                          userInfo: [NSLocalizedDescriptionKey: tr("本机空间不足以下载源文件。请先在「本机存储」释放空间。")])
        }
        // Launch Services discards arguments from a sandboxed caller. This private
        // service can only run the two vendor commands on files chosen in Finder.
        let launch = NSWorkspace.OpenConfiguration()
        launch.createsNewApplicationInstance = true
        launch.arguments = operation.arguments + paths
        _ = try await workspace.openApplication(at: application, configuration: launch)
    }
}
