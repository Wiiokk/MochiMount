import Foundation
import LocalAuthentication
import Security
import Testing
@testable import KCloudPlus

struct QuietKeychainTests {
    @Test func backgroundQueriesDisableBothKeychainInteractionPaths() throws {
        let query = try QuietKeychain.query(service: "unit-test", account: UUID().uuidString)
        let context = try #require(query[kSecUseAuthenticationContext as String] as? LAContext)
        #expect(context.interactionNotAllowed)
        var allowed = DarwinBoolean(true)
        #expect(SecKeychainGetUserInteractionAllowed(&allowed) == errSecSuccess)
        #expect(!allowed.boolValue)
    }
}
