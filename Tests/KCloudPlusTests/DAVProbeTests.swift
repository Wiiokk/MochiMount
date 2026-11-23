import Foundation
import Testing
@testable import KCloudPlus

struct DAVProbeTests {
    private func response(_ content: String) -> Data {
        Data("""
            <d:multistatus xmlns:d="DAV:"><d:response><d:href>/webdav/</d:href>
            \(content)
            </d:response></d:multistatus>
            """.utf8)
    }

    private func propstat(_ properties: String, _ status: Int) -> String {
        "<d:propstat><d:prop>\(properties)</d:prop><d:status>HTTP/1.1 \(status) Message</d:status></d:propstat>"
    }

    @Test func testReadableCollectionEvenWhenUnrelatedPropertyIsUnavailable() throws {
        let missingProperty = propstat("<d:displayname/>", 404)
        let collection = propstat("<d:resourcetype><d:collection/></d:resourcetype>", 200)
        try DAVProbe.validateCollection(response(missingProperty + collection))
    }

    @Test func testMultistatusChecksInnerFailureAndResourceType() {
        let forbidden = response("<d:status>HTTP/1.1 403 Forbidden</d:status>")
        let missingType = response(propstat("<d:resourcetype/>", 404))
        let file = response(propstat("<d:resourcetype/>", 200))
        for (data, expected) in [(forbidden, DAVProbeError.http(403)), (missingType, .http(404)), (file, .notDirectory)] {
            #expect(throws: expected) { try DAVProbe.validateCollection(data) }
        }
    }

    @Test func testRejectsNonDAVAndDocumentsWithDTD() {
        let legitimate = String(decoding: response(propstat("<d:resourcetype><d:collection/></d:resourcetype>", 200)), as: UTF8.self)
        for text in ["<html/>", legitimate.replacingOccurrences(of: "DAV:", with: "example:"), "<!DOCTYPE d:multistatus>" + legitimate] {
            #expect(throws: DAVProbeError.unexpectedResponse) { try DAVProbe.validateCollection(Data(text.utf8)) }
        }
    }

    @Test func testRedirectMayKeepOnlySameSchemeHostAndEffectivePort() throws {
        let origin = try #require(URL(string: "https://webdav.123pan.cn/webdav"))
        for path in ["https://WEBDAV.123pan.cn:443/webdav/", "https://webdav.123pan.cn/other"] {
            let next = try #require(URL(string: path))
            #expect(DAVProbe.permittedRedirect(from: origin, to: next))
        }
        for path in ["http://webdav.123pan.cn/webdav", "https://example.org/webdav", "https://webdav.123pan.cn:8443/webdav",
                     "https://user@webdav.123pan.cn/webdav", "https://webdav.123pan.cn/webdav?token=x"] {
            let next = try #require(URL(string: path))
            #expect(!DAVProbe.permittedRedirect(from: origin, to: next))
        }
    }

    @Test func testInternetCredentialsRequireTLSAndURLWithoutSecrets() throws {
        try DAVProbe.validateEndpoint(#require(URL(string: "http://127.0.0.1:8080/dav")))
        for path in ["http://webdav.123pan.cn/webdav", "https://user:pw@example.org/dav", "https://example.org/dav#abc"] {
            let url = try #require(URL(string: path))
            #expect(throws: DAVProbeError.self) { try DAVProbe.validateEndpoint(url) }
        }
    }
}
