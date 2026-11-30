import Foundation
import Testing
@testable import KCloudPlus

struct ConfigurationTests {
    @Test func accountSpecificEndpointsAndChinesePaths() throws {
        let url = try ConnectionProfile.validatedEndpoint(" https://webdav-123.pd1.123pan.cn/webdav/工作 空间 ")
        #expect(url.host == "webdav-123.pd1.123pan.cn")
        #expect(url.path(percentEncoded: false) == "/webdav/工作 空间")
        let profile = ConnectionProfile(endpoint: url, username: "sample", credentialID: "test")
        #expect(profile.matches(endpoint: url, username: "sample"))
        #expect(!profile.matches(endpoint: url, username: "another"))
        #expect(!profile.matches(endpoint: try ConnectionProfile.validatedEndpoint(ConnectionProfile.defaultEndpoint), username: "sample"))
    }

    @Test func mountNameCannotChangeItsParentDirectory() throws {
        for name in [".", "..", "../Documents", "folder/drive", "  "] {
            var bad = MountPreferences()
            bad.volumeName = name
            #expect(throws: CloudFailure.self) { try bad.validated() }
        }
        var valid = MountPreferences()
        valid.directory = "~/Movies"
        valid.volumeName = "  工作 云盘  "
        let mount = try valid.validated()
        #expect(mount.target.lastPathComponent == "工作 云盘")
        #expect(mount.target.deletingLastPathComponent().path == FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies").path)
    }

    @MainActor @Test func savedMountOptionsSurviveRelaunch() throws {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let file = sandbox.appendingPathComponent("configuration.json")
        let model = CloudModel(file: file)
        model.volumeName = "摄影"
        model.readOnly = true
        model.finderCacheHours = 168
        model.healthIntervalSeconds = 600
        model.diskReserveGiB = 10
        try model.setIssueNotifications(true)
        #expect(model.savedFinderCacheHours == 24)
        model.saveSettings()
        #expect(model.savedFinderCacheHours == 168)
        let restored = CloudModel(file: file)
        #expect(restored.volumeName == "摄影") // Legacy mount-point name remains available for migration.
        #expect(restored.savedVolumeName == "123云盘")
        #expect(restored.readOnly)
        #expect(restored.finderCacheHours == 168)
        #expect(restored.savedFinderCacheHours == 168)
        #expect(restored.healthIntervalSeconds == 600)
        #expect(restored.savedDiskReserveGiB == 10 && restored.diskReserveGiB == 10)
        #expect(restored.issueNotificationsEnabled)
        #expect(!restored.isConfigured)
        #expect(!restored.isMounted)
    }

    @Test func oldOrDamagedProfessionalSettingsKeepTheProfileAndOtherFields() throws {
        let original: [String: Any] = [
            "volumeName": "旧位置", "directory": "/tmp", "readOnly": true, "mountOnLaunch": true,
            "reconnectAfterInterruption": false
        ]
        let cases: [([String: Any], Int, Int)] = [
            ([:], 24, 180),
            (["finderCacheHours": "broken", "healthIntervalSeconds": 60], 24, 60),
            (["finderCacheHours": 72, "healthIntervalSeconds": NSNull()], 72, 180),
            (["finderCacheHours": 0, "healthIntervalSeconds": -60], 24, 180),
            (["finderCacheHours": 720, "healthIntervalSeconds": 600], 720, 600)
        ]
        for (fields, hours, seconds) in cases {
            let mount = original.merging(fields) { _, new in new }
            let json: [String: Any] = [
                "mount": mount,
                "profile": ["endpoint": "https://example.test/dav", "username": "fixture", "credentialID": "existing-id"]
            ]
            let data = try JSONSerialization.data(withJSONObject: json)
            let config = try JSONDecoder().decode(AppConfiguration.self, from: data)
            #expect(config.profile?.credentialID == "existing-id")
            #expect(config.mount.readOnly && config.mount.mountOnLaunch && !config.mount.reconnectAfterInterruption)
            #expect(config.mount.finderCacheHours == hours)
            #expect(config.mount.healthIntervalSeconds == seconds)
            #expect(config.mount.diskReserveGiB == 0 && !config.mount.issueNotifications)
        }
        var invalid = MountPreferences()
        invalid.finderCacheHours = -1
        invalid.healthIntervalSeconds = 0
        let normalized = try invalid.validated()
        #expect(normalized.finderCacheHours == 24 && normalized.healthIntervalSeconds == 180)
    }
}
