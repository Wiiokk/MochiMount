import Foundation
import Testing
@testable import KCloudPlus

@Test func loginWindowPreferenceDefaultsToHiddenAndPersistsEachChoice() throws {
    let suite = "MochiMountTests.LoginWindow." + UUID().uuidString
    let settings = try #require(UserDefaults(suiteName: suite))
    defer { settings.removePersistentDomain(forName: suite) }

    #expect(LoginWindowPreference.isEnabled(in: settings))
    #expect(settings.object(forKey: LoginWindowPreference.key) == nil)

    settings.set(false, forKey: LoginWindowPreference.key)
    let nextLaunch = try #require(UserDefaults(suiteName: suite))
    #expect(!LoginWindowPreference.isEnabled(in: nextLaunch))

    nextLaunch.set(true, forKey: LoginWindowPreference.key)
    #expect(LoginWindowPreference.isEnabled(in: settings))
}
