import CryptoKit
import Darwin
import Foundation

/// Private state for the helper serving one upstream collection at one local mount point.
struct MountRelay {
    struct Registration: Codable, Equatable {
        let instance: UUID
        let port: Int
        let process: ProcessStamp
        let usernameDigest: String
    }

    struct ProcessStamp: Codable, Equatable {
        let pid: Int32
        let seconds: UInt64
        let microseconds: UInt64

        init?(_ pid: Int32) {
            guard pid > 0 else { return nil }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout.size(ofValue: info))
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == getuid(),
                  info.pbi_status != SZOMB else { return nil }
            self.pid = pid
            seconds = info.pbi_start_tvsec
            microseconds = info.pbi_start_tvusec
        }

        var isRunning: Bool { ProcessStamp(pid) == self }
    }

    struct Started {
        let url: URL
        let token: String
        let process: Process
        let registration: Registration
    }

    private struct Ready: Decodable { let port: Int }
    private struct Input: Encodable {
        let endpoint: String
        let username: String
        let password: String
        let token: String
        let mountPath: String
        let directory: String
        let port: Int
    }

    let endpoint: URL
    let point: URL

    static var executable: URL? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/KCloudRelay")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    private var container: URL {
        let key = Self.digest(endpoint.absoluteString + "\0" + point.path)
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/KCloud+/Relays", isDirectory: true)
            .appendingPathComponent(key, isDirectory: true)
    }

    private var stateURL: URL { container.appendingPathComponent("registration.json") }

    private static func digest(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func registration() -> Registration? {
        guard let bytes = try? Data(contentsOf: stateURL),
              let state = try? JSONDecoder().decode(Registration.self, from: bytes),
              (1...65535).contains(state.port) else { return nil }
        return state
    }

    static func isKernelSource(_ source: String, forPort port: Int) -> Bool {
        // Darwin can truncate f_mntfromname in the middle of a percent escape. The dedicated
        // port belongs to one registered mount and serves exactly one authorized collection.
        guard (1...65535).contains(port) else { return false }
        let origin = "http://127.0.0.1:\(port)"
        return source == origin || source.hasPrefix(origin + "/")
    }

    func localURL(_ state: Registration) -> URL {
        var parts = URLComponents()
        parts.scheme = "http"
        parts.host = "127.0.0.1"
        parts.port = state.port
        parts.percentEncodedPath = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? "/"
        return parts.url!
    }

    private static func token(for id: UUID, password: String) -> String {
        // The random per-mount salt persists. The upstream password and the derived token never do.
        Data(HMAC<SHA256>.authenticationCode(for: Data(("KCloudRelay:" + id.uuidString).utf8),
             using: SymmetricKey(data: Data(password.utf8)))).base64EncodedString()
    }

    func localProbeToken(for state: Registration, username: String, password: String) throws -> String {
        guard state.usernameDigest == Self.digest(username) else {
            throw CloudFailure(tr("此卷属于另一条授权连接，请核对当前挂载。"))
        }
        let readyURL = instanceDirectory(state.instance).appendingPathComponent("ready.json")
        guard state.process.isRunning, registration() == state,
              let data = try? Data(contentsOf: readyURL),
              (try? JSONDecoder().decode(Ready.self, from: data))?.port == state.port else {
            throw CloudFailure(tr("无法确认本地传输助手的进程及原挂载端口，请重新运行检查。"))
        }
        return Self.token(for: state.instance, password: password)
    }

    func activity(_ state: Registration) -> URL { instanceDirectory(state.instance).appendingPathComponent("activity.json") }

    private func instanceDirectory(_ id: UUID) -> URL {
        container.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    /// Mounting and restoring the same profile must not overwrite another app instance's port registration.
    func lock() throws -> Int32 {
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var statInfo = stat()
        guard lstat(container.path, &statInfo) == 0, (statInfo.st_mode & S_IFMT) == S_IFDIR,
              statInfo.st_uid == getuid(), (statInfo.st_mode & 0o077) == 0 else {
            throw CloudFailure(tr("无法使用传输助手的私有目录。请检查本地应用数据的权限。"))
        }
        let fd = Darwin.open(container.appendingPathComponent("lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CloudFailure(tr("无法打开传输助手的状态锁。")) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(fd)
            throw CloudFailure(tr("另一个 MochiMount 实例正在处理此挂载，请稍后重试。"))
        }
        return fd
    }

    func start(executable: URL, username: String, password: String, account: String? = nil, restoring existing: Registration? = nil) throws -> Started {
        if let existing, existing.usernameDigest != Self.digest(username) {
            throw CloudFailure(tr("此卷属于另一条授权连接，请先从访达推出原卷。"))
        }
        let id = existing?.instance ?? UUID()
        let directory = instanceDirectory(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let ready = directory.appendingPathComponent("ready.json")
        if FileManager.default.fileExists(atPath: ready.path) { try FileManager.default.removeItem(at: ready) }
        let token = Self.token(for: id, password: password)
        let input = Input(endpoint: endpoint.absoluteString, username: username, password: password, token: token,
                          mountPath: MountService.kernelPath(for: point), directory: directory.path, port: existing?.port ?? 0)
        var bytes = try JSONEncoder().encode(input)
        bytes.append(10)
        guard bytes.count <= 65536 else { throw CloudFailure(tr("连接参数过长，无法启动本地传输助手。")) }

        let pipe = Pipe()
        let process = Process()
        process.executableURL = executable
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        do {
            try pipe.fileHandleForWriting.write(contentsOf: bytes)
            try pipe.fileHandleForWriting.close()
            let deadline = ProcessInfo.processInfo.systemUptime + 6
            while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
                if let raw = try? Data(contentsOf: ready), let port = (try? JSONDecoder().decode(Ready.self, from: raw))?.port,
                   (1...65535).contains(port), existing == nil || existing?.port == port,
                   let stamp = ProcessStamp(process.processIdentifier) {
                    let registration = Registration(instance: id, port: port, process: stamp, usernameDigest: Self.digest(username))
                    try JSONEncoder().encode(registration).write(to: stateURL, options: .atomic)
                    try? JSONEncoder().encode(stamp).write(to: directory.appendingPathComponent("owner.json"), options: .atomic)
                    prune(except: id)
                    return Started(url: localURL(registration), token: token, process: process, registration: registration)
                }
                Thread.sleep(forTimeInterval: 0.04)
            }
            throw CloudFailure(tr("本地传输助手未能监听回环端口。请检查是否有其他程序占用了该端口。"))
        } catch {
            if process.isRunning { process.terminate() }
            if existing == nil { removeInstance(directory) }
            throw error
        }
    }

    func abandon(_ started: Started) {
        if started.process.isRunning { started.process.terminate() }
        if registration()?.instance == started.registration.instance { try? FileManager.default.removeItem(at: stateURL) }
        removeInstance(instanceDirectory(started.registration.instance))
    }

    func forgetInactive() {
        guard let current = registration() else { return }
        if current.process.isRunning {
            // Only the previously launched PID with its recorded process start time may be stopped.
            _ = kill(current.process.pid, SIGTERM)
            for _ in 0..<25 where current.process.isRunning { Thread.sleep(forTimeInterval: 0.04) }
        }
        guard !current.process.isRunning else { return }
        prune(except: current.instance)
        removeInstance(instanceDirectory(current.instance))
        _ = unlink(stateURL.path)
    }

    private func prune(except current: UUID) {
        let urls = (try? FileManager.default.contentsOfDirectory(at: container, includingPropertiesForKeys: nil)) ?? []
        for url in urls {
            guard let id = UUID(uuidString: url.lastPathComponent), id != current,
                  let data = try? Data(contentsOf: url.appendingPathComponent("owner.json")),
                  let stamp = try? JSONDecoder().decode(ProcessStamp.self, from: data), !stamp.isRunning else { continue }
            removeInstance(url)
        }
    }

    private func removeInstance(_ url: URL) {
        // Only unlink the helper's own metadata. Never recursively delete an arbitrary directory.
        for name in ["ready.json", "owner.json", "activity.json"] { _ = unlink(url.appendingPathComponent(name).path) }
        _ = rmdir(url.path)
    }
}
