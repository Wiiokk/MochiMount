import Foundation
import Testing
@testable import KCloudPlus

struct DiagnosticsTests {
    @Test @MainActor func summaryIncludesStateButOmitsAccountAndPaths() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("profile.json")
        let profile = ConnectionProfile(endpoint: URL(string: "https://fixture.invalid/private-folder")!,
            username: "qa-account-example", credentialID: "qa-key-example")
        let configuration = AppConfiguration(profile: profile)
        try JSONEncoder().encode(configuration).write(to: file)
        let model = CloudModel(file: file)
        model.password = "test-only-input"
        let text = model.diagnosticsReport(at: Date(timeIntervalSince1970: 0))
        #expect(text.contains("已保存连接  是"))
        #expect(text.contains("1970-01-01"))
        for privateValue in [profile.username, profile.credentialID, profile.endpoint.host!, "private-folder",
                             model.password, directory.path] {
            #expect(!text.contains(privateValue))
        }
    }
}
