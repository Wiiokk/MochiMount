import AppKit
import Darwin
import Foundation
import NetFS

enum MountService {
    private static let operations = DispatchQueue(label: "KCloudPlus.mount-operations", qos: .userInitiated)

    /// Only a WebDAV volume at this profile's exact mount point belongs to the connection.
    static func mountedVolume(for endpoint: URL, at mountPoint: URL?) -> URL? {
        guard let mountPoint, let volume = volume(at: mountPoint), matches(volume, endpoint: endpoint, point: mountPoint) else { return nil }
        return volume.url
    }

    static func trackingActivity(for endpoint: URL, at mountPoint: URL) -> URL? {
        guard let active = volume(at: mountPoint) else { return nil }
        let relay = MountRelay(endpoint: endpoint, point: canonicalPoint(mountPoint))
        guard let state = relay.registration(), active.matchesRelay(port: state.port), state.process.isRunning else { return nil }
        return relay.activity(state)
    }

    static func forgetTracking(for endpoint: URL, at mountPoint: URL) {
        operations.async {
            let relay = MountRelay(endpoint: endpoint, point: canonicalPoint(mountPoint))
            guard relay.registration() != nil, let fd = try? relay.lock() else { return }
            defer { close(fd) }
            if let volume = volume(at: mountPoint), matches(volume, endpoint: endpoint, point: mountPoint) { return }
            relay.forgetInactive()
        }
    }

    static func restoreTrackingIfNeeded(for endpoint: URL, username: String, password: String, at mountPoint: URL, account: String? = nil) async throws {
        try await perform {
            let relay = MountRelay(endpoint: endpoint, point: canonicalPoint(mountPoint))
            guard let active = volume(at: mountPoint), !active.matches(endpoint),
                  let state = relay.registration(), active.matchesRelay(port: state.port), !state.process.isRunning else { return }
            let fd = try relay.lock()
            defer { close(fd) }
            guard let current = relay.registration(), let confirmed = volume(at: mountPoint),
                  confirmed.matchesRelay(port: current.port), !current.process.isRunning else { return }
            guard let executable = MountRelay.executable else {
                throw Failure(tr("当前挂载依赖本地传输助手，请打开完整的 MochiMount 应用以恢复服务。"))
            }
            _ = try relay.start(executable: executable, username: username, password: password, account: account, restoring: current)
        }
    }

    /// Probe the same DAV route used by Finder. Exactly one route receives credentials per check.
    static func checkConnection(for endpoint: URL, username: String, password: String,
                                mountedAt mountPoint: URL?, timeout: TimeInterval = 15, account: String? = nil) async throws -> DAVProbeResult {
        guard let mountPoint else {
            return try await DAVProbe.check(endpoint: endpoint, username: username, password: password, timeout: timeout)
        }
        try await restoreTrackingIfNeeded(for: endpoint, username: username, password: password, at: mountPoint, account: account)
        try Task.checkCancellation()
        guard let active = volume(at: mountPoint) else { throw Failure(tr("挂载已断开。"), code: ENOTCONN) }
        if active.matches(endpoint) {
            return try await DAVProbe.check(endpoint: endpoint, username: username, password: password, timeout: timeout)
        }
        let relay = MountRelay(endpoint: endpoint, point: canonicalPoint(mountPoint))
        guard let state = relay.registration(), active.matchesRelay(port: state.port) else {
            throw Failure(tr("挂载点与当前连接不匹配，请刷新磁盘状态。"))
        }
        let token = try relay.localProbeToken(for: state, username: username, password: password)
        let result = try await DAVProbe.check(endpoint: relay.localURL(state), username: "kcloud", password: token, timeout: timeout)
        guard state.process.isRunning, relay.registration() == state,
              volume(at: mountPoint)?.matchesRelay(port: state.port) == true else {
            throw Failure(tr("检查过程中挂载路径已变化，将重新确认连接。"), code: EAGAIN)
        }
        return result
    }

    private static func matches(_ volume: Volume, endpoint: URL, point: URL) -> Bool {
        if volume.matches(endpoint) { return true }
        let relay = MountRelay(endpoint: endpoint, point: canonicalPoint(point))
        guard let state = relay.registration() else { return false }
        return volume.matchesRelay(port: state.port)
    }

    static func hasLegacyWebDAVVolume(at point: URL) -> Bool {
        guard let found = volume(at: point) else { return false }
        return found.fileSystem == "webdav" && found.owner == getuid()
    }

    static func isReadOnly(at mountPoint: URL) -> Bool? {
        volume(at: mountPoint)?.readOnly
    }

    static func mount(endpoint: URL, username: String, password: String, mountPoint: URL?, readOnly: Bool, account: String? = nil) async throws -> URL {
        try await perform {
            guard let parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
                  ["https", "http"].contains(parts.scheme?.lowercased() ?? ""), parts.host?.isEmpty == false,
                  parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else {
                throw Failure(tr("请输入有效的 WebDAV 地址，并在独立的凭据栏中填写账号和授权码。"))
            }
            guard let mountPoint, mountPoint.isFileURL, mountPoint.path != "/" else {
                throw Failure(tr("请选择一个本地挂载目录。"))
            }
            let point = canonicalPoint(mountPoint)
            let relay = MountRelay(endpoint: endpoint, point: point)
            let helper = MountRelay.executable
            let fd = helper != nil ? try relay.lock() : nil
            defer { if let fd { close(fd) } }
            if let existing = volume(at: point) {
                guard matches(existing, endpoint: endpoint, point: point) else { throw Failure(tr("挂载目录已被另一个卷使用，请选择其他目录。")) }
                guard !readOnly || existing.readOnly else {
                    throw Failure(tr("此卷目前可写，请先卸载再以只读模式挂载。"))
                }
                return existing.url
            }

            // NetFS receives account and password separately. No shell, URL userinfo, or process arguments.
            try prepareDirectory(point)
            let started = try helper.map { try relay.start(executable: $0, username: username, password: password, account: account) }
            let source = started?.url ?? endpoint
            var keepRelay = false
            defer { if let started, !keepRelay { relay.abandon(started) } }
            let openOptions = NSMutableDictionary(dictionary: [
                kNAUIOptionKey: kNAUIOptionNoUI,
                kNetFSAllowLoopbackKey: true,
                kNetFSForceNewSessionKey: true
            ])
            let mountOptions = NSMutableDictionary(dictionary: [
                kNetFSMountAtMountDirKey: true,
                kNetFSMountFlagsKey: NSNumber(value: MNT_DONTBROWSE | (readOnly ? MNT_RDONLY : 0))
            ])
            var paths: Unmanaged<CFArray>?
            let status = NetFSMountURLSync(source as CFURL, point as CFURL, (started == nil ? username : "kcloud") as CFString,
                                           (started?.token ?? password) as CFString, openOptions, mountOptions, &paths)
            let reportedPaths = paths?.takeRetainedValue() as? [String] ?? []
            // Keep an acknowledged mount's backend alive even if a later kernel lookup is inconclusive.
            if status == 0 && reportedPaths.contains(where: { canonicalPoint(URL(fileURLWithPath: $0)) == point }) {
                keepRelay = true
            }
            if let actual = volume(at: point),
               started.map({ actual.matchesRelay(port: $0.registration.port) }) ?? actual.matches(endpoint) {
                keepRelay = true
                guard !readOnly || actual.readOnly else {
                    if Darwin.unmount(actual.url.path, 0) != 0 {
                        throw Failure(tr("系统将卷挂载为可写，且暂时无法卸载。请关闭占用文件后卸载。"))
                    }
                    keepRelay = false
                    throw Failure(tr("系统未应用只读选项，已卸载此次连接。"))
                }
                return actual.url
            }
            if status == EEXIST || status == EBUSY || reportedPaths.contains(where: { canonicalPoint(URL(fileURLWithPath: $0)) != point }) {
                throw Failure(tr("同一 WebDAV 服务已在别处挂载，或此目录正被占用。请在访达中确认现有卷。"))
            }
            guard status == 0 else { throw mountError(status) }
            throw Failure(tr("系统返回成功，但指定目录中未找到匹配的 WebDAV 卷。请检查挂载位置。"))
        }
    }

    static func unmount(at mountPoint: URL, endpoint: URL) async throws {
        try await perform {
            guard let active = volume(at: mountPoint) else { return }
            guard matches(active, endpoint: endpoint, point: mountPoint) else { throw Failure(tr("挂载位置已由其他卷使用。")) }
            if Darwin.unmount(active.url.path, 0) != 0 {
                let code = errno
                if (code == EINVAL || code == ENOENT), volume(at: mountPoint) == nil { return }
                if code == EBUSY { throw Failure(tr("卷上仍有文件被占用，请关闭文件或等待传输结束后再卸载。")) }
                throw Failure(tr("macOS 无法卸载此卷（系统代码 \(code)）。"))
            }
        }
    }

    @MainActor
    static func openInFinder(_ url: URL) throws {
        guard url.isFileURL, let active = volume(at: url), active.fileSystem == "webdav",
              active.owner == getuid() else { throw Failure(tr("此卷已卸载，请重新连接。")) }
        guard NSWorkspace.shared.open(active.url) else { throw Failure(tr("访达无法打开此卷。")) }
    }

    private struct Failure: LocalizedError {
        let message: String
        let code: Int32?
        init(_ message: String, code: Int32? = nil) { self.message = message; self.code = code }
        var errorDescription: String? { message }
    }

    static func isTransient(_ error: Error) -> Bool {
        guard let code = (error as? Failure)?.code else { return false }
        return [ENETDOWN, ENETUNREACH, EHOSTUNREACH, EHOSTDOWN, ETIMEDOUT, ECONNREFUSED,
                ECONNRESET, ENETRESET, ENOTCONN, EAGAIN].contains(code)
    }

    private static func mountError(_ code: Int32) -> Failure {
        let detail: String
        switch code {
        case EAUTH, EACCES, -5000, -5999: detail = tr("请核对 WebDAV 用户名、授权码、服务权限以及本地目录权限。")
        case ENOENT, ENODEV: detail = tr("请检查 WebDAV 路径，以及本地目录是否可用。")
        case EHOSTUNREACH, ENETUNREACH, ETIMEDOUT, ECONNREFUSED: detail = tr("请检查网络连接、代理和 WebDAV 服务地址。")
        case EPERM: detail = tr("macOS 拒绝系统挂载服务访问此位置。请在挂载选项中选择主目录下的普通文件夹，例如 ~/MochiMount。系统可能限制访问 ~/Library/Application Support 等受保护目录。")
        default: detail = tr("请先运行连接诊断，再核对挂载目录和系统网络设置。")
        }
        return Failure(tr("macOS 挂载失败（NetFS \(code)）。\(detail)"), code: code)
    }

    private static func perform<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            operations.async { continuation.resume(with: Result { try work() }) }
        }
    }

    private static func canonicalPoint(_ url: URL) -> URL {
        // Resolve aliases on the local parent, without opening a potentially disconnected DAV volume.
        url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
            .appendingPathComponent(url.lastPathComponent, isDirectory: true)
    }

    static func kernelPath(for point: URL) -> String {
        // Resolve only the local parent. Even a stale WebDAV leaf must remain safe to query.
        let parent = point.deletingLastPathComponent().path
        guard let raw = realpath(parent, nil) else { return point.path }
        defer { free(raw) }
        return (String(cString: raw) as NSString).appendingPathComponent(point.lastPathComponent)
    }

    private static func prepareDirectory(_ point: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: point.deletingLastPathComponent(), withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        var info = stat()
        if lstat(point.path, &info) != 0 {
            guard errno == ENOENT else { throw Failure(tr("无法检查所选挂载目录的权限。")) }
            if mkdir(point.path, 0o700) != 0 && errno != EEXIST {
                if point.deletingLastPathComponent().path == "/Volumes" {
                    throw Failure(tr("普通账户无法在 /Volumes 中新建自定义挂载点，请在挂载选项中选择 ~/MochiMount 等可写位置。"))
                }
                throw Failure(tr("无法创建挂载目录，请检查上级目录的写入权限。"))
            }
            guard lstat(point.path, &info) == 0 else { throw Failure(tr("创建后无法访问挂载目录。")) }
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else {
            throw Failure(tr("请选择当前用户拥有的普通文件夹。挂载点不能是文件或符号链接。"))
        }
        guard try files.contentsOfDirectory(atPath: point.path).isEmpty else {
            throw Failure(tr("挂载目录内已有文件。请选择空文件夹，原有文件将保留。"))
        }
    }

    private struct Volume {
        let url: URL
        let source: String
        let fileSystem: String
        let owner: uid_t
        let readOnly: Bool

        func matchesRelay(port: Int) -> Bool {
            fileSystem == "webdav" && owner == getuid() && MountRelay.isKernelSource(source, forPort: port)
        }

        func matches(_ endpoint: URL) -> Bool {
            guard fileSystem == "webdav", owner == getuid(),
                  let remote = URLComponents(string: source),
                  let requested = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else { return false }
            let scheme = requested.scheme?.lowercased()
            let defaultPort = scheme == "https" ? 443 : 80
            return remote.scheme?.lowercased() == scheme && remote.host?.lowercased() == requested.host?.lowercased()
                && (remote.port ?? defaultPort) == (requested.port ?? defaultPort)
                && pathParts(remote) == pathParts(requested)
        }

        private func pathParts(_ components: URLComponents) -> [String] {
            var parts = components.percentEncodedPath.components(separatedBy: "/")
            while parts.last == "" { parts.removeLast() }
            return parts.map { $0.removingPercentEncoding ?? $0 }
        }
    }

    private static func volume(at point: URL) -> Volume? {
        guard point.isFileURL else { return nil }
        let path = kernelPath(for: point)
        var records: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&records, MNT_NOWAIT)
        guard count > 0, let records else { return nil }
        defer { free(records) }
        for var info in UnsafeBufferPointer(start: records, count: Int(count)) {
            let mountedPath = string(from: &info.f_mntonname)
            guard mountedPath == path else { continue }
            let url = canonicalPoint(point)
            return Volume(url: url, source: string(from: &info.f_mntfromname), fileSystem: string(from: &info.f_fstypename),
                          owner: info.f_owner, readOnly: (info.f_flags & UInt32(MNT_RDONLY)) != 0)
        }
        return nil
    }

    private static func string<T>(from buffer: inout T) -> String {
        withUnsafeBytes(of: &buffer) { bytes in String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
