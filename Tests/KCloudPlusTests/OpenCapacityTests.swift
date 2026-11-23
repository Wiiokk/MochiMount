import Foundation
import Testing
@testable import KCloudPlus

struct OpenCapacityTests {
    private let root = URL(string: "https://webdav.123pan.cn/webdav")!
    private let example = Data("""
        {"code":0,"data":{"uid":77,"passport":"13900000001","mail":"person@example.test",
         "nickname":"Display name","spaceUsed":123456789,"spacePermanent":2199023255552,"spaceTemp":0}}
        """.utf8)

    @Test func mapsThreeIndependentCategoriesAfterMatchingTheAccount() throws {
        let capacity = try OpenCapacity.parse(example, webDAVAccount: "+8613900000001", endpoint: root)
        #expect(capacity == OpenCapacity(used: 123456789, permanent: 2199023255552, temporary: 0))
        #expect(try OpenCapacity.parse(example, webDAVAccount: "PERSON@EXAMPLE.TEST", endpoint: root) == capacity)
        let missing = Data(#"{"code":0,"data":{"mail":"person@example.test","spaceTemp":0}}"#.utf8)
        let partial = try OpenCapacity.parse(missing, webDAVAccount: "person@example.test", endpoint: root)
        #expect(partial == OpenCapacity(used: nil, permanent: nil, temporary: 0))
    }

    @Test func refusesMismatchesMaskedValuesAndUnverifiedUID() throws {
        for account in ["13900000002", "139****0001", "77", "Display name", "different@example.test"] {
            #expect(throws: OpenCapacity.CapacityError.accountMismatch) {
                try OpenCapacity.parse(example, webDAVAccount: account, endpoint: root)
            }
        }
        let otherUID = try #require(URL(string: "https://webdav-78.pd1.123pan.cn/webdav"))
        #expect(throws: OpenCapacity.CapacityError.accountMismatch) {
            try OpenCapacity.parse(example, webDAVAccount: "person@example.test", endpoint: otherUID)
        }
    }

    @Test func tokenOnlyGoesToOfficialUserInfoAndNeverIntoTheURL() throws {
        let request = try OpenCapacity.buildRequest(token: "Bearer dummy-open-token", endpoint: root)
        #expect(request.url?.absoluteString == "https://open-api.123pan.com/api/v1/user/info")
        #expect(request.httpMethod == "GET" && request.httpBody == nil)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer dummy-open-token")
        #expect(request.value(forHTTPHeaderField: "Platform") == "open_platform")
        #expect(throws: OpenCapacity.CapacityError.invalidToken) { try OpenCapacity.buildRequest(token: "one\ntwo", endpoint: root) }
        let other = try #require(URL(string: "https://webdav.123pan.cn.example.test/webdav"))
        #expect(throws: OpenCapacity.CapacityError.otherProvider) { try OpenCapacity.buildRequest(token: "dummy", endpoint: other) }
    }

    @Test func surfacesBusinessFailureAndRejectsInvalidCounters() {
        #expect(throws: OpenCapacity.CapacityError.service(401)) {
            try OpenCapacity.parse(Data(#"{"code":401,"data":null}"#.utf8), webDAVAccount: "13900000001", endpoint: root)
        }
        #expect(throws: OpenCapacity.CapacityError.invalidResponse) {
            try OpenCapacity.parse(Data(#"{"code":0,"data":{"mail":"a@example.test","spaceUsed":-1}}"#.utf8), webDAVAccount: "a@example.test", endpoint: root)
        }
    }
}
