import Foundation

struct CloudFailure: LocalizedError {
    let text: String
    init(_ text: String) { self.text = text }
    var errorDescription: String? { text }
}

struct ConnectionProfile: Codable, Equatable {
    static let defaultEndpoint = "https://webdav.123pan.cn/webdav"
    let endpoint: URL
    let username: String
    let credentialID: String

    static func validatedEndpoint(_ input: String) throws -> URL {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: text) else { throw DAVProbeError.invalidEndpoint }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        guard let url = components.url else { throw DAVProbeError.invalidEndpoint }
        try DAVProbe.validateEndpoint(url)
        return url
    }

    func matches(endpoint: URL, username: String) -> Bool {
        self.endpoint == endpoint && self.username == username
    }
}

struct MountPreferences: Codable, Equatable {
    static let finderCacheHourChoices = FinderCacheRetention.supportedHours
    static let healthIntervalChoices = [60, 180, 600]
    static let defaultFinderCacheHours = FinderCacheRetention.defaultHours
    static let defaultHealthIntervalSeconds = 180
    static let defaultDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("KCloud+", isDirectory: true).path
    var volumeName = tr("123 云盘")
    var directory = defaultDirectory
    var readOnly = false
    var mountOnLaunch = false
    var reconnectAfterInterruption = true
    var finderCacheHours = defaultFinderCacheHours
    var healthIntervalSeconds = defaultHealthIntervalSeconds
    var diskReserveGiB = 0
    var issueNotifications = false

    private static func healthSeconds(_ value: Int?) -> Int {
        guard let value, healthIntervalChoices.contains(value) else { return defaultHealthIntervalSeconds }
        return value
    }

    func validated() throws -> MountPreferences {
        var clean = self
        clean.volumeName = volumeName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.volumeName.isEmpty, clean.volumeName != ".", clean.volumeName != "..",
              clean.volumeName.utf8.count <= 220,
              clean.volumeName.rangeOfCharacter(from: CharacterSet(charactersIn: "/:").union(.controlCharacters)) == nil else {
            throw CloudFailure(tr("请输入有效的磁盘名称。名称不能含斜线、冒号或换行。"))
        }
        let path = (directory.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        guard path.hasPrefix("/"), !path.contains("\0") else {
            throw CloudFailure(tr("请选择本地挂载目录，或输入以 / 开头的绝对路径。"))
        }
        clean.directory = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
        clean.finderCacheHours = FinderCacheRetention.validated(finderCacheHours)
        clean.healthIntervalSeconds = Self.healthSeconds(healthIntervalSeconds)
        clean.diskReserveGiB = CacheDiskPressure.validated(diskReserveGiB)
        return clean
    }

    var target: URL {
        URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(volumeName, isDirectory: true)
    }
}

extension MountPreferences {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        volumeName = try values.decode(String.self, forKey: .volumeName)
        directory = try values.decode(String.self, forKey: .directory)
        readOnly = try values.decode(Bool.self, forKey: .readOnly)
        mountOnLaunch = try values.decode(Bool.self, forKey: .mountOnLaunch)
        reconnectAfterInterruption = try values.decodeIfPresent(Bool.self, forKey: .reconnectAfterInterruption) ?? true
        finderCacheHours = FinderCacheRetention.validated(try? values.decode(Int.self, forKey: .finderCacheHours))
        healthIntervalSeconds = Self.healthSeconds(try? values.decode(Int.self, forKey: .healthIntervalSeconds))
        diskReserveGiB = CacheDiskPressure.validated(try? values.decode(Int.self, forKey: .diskReserveGiB))
        issueNotifications = (try? values.decode(Bool.self, forKey: .issueNotifications)) ?? false
    }
}

struct AppConfiguration: Codable {
    var profile: ConnectionProfile?
    var mount = MountPreferences()
    var intentRecord: MountIntentRecord?
    // A readable extension keychain entry alone cannot establish that it
    // received a newly rotated password or permission change before a restart.
    var pendingFinderConfiguration: String?
}
