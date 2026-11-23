import Foundation
import Testing
@testable import KCloudPlus

struct DAVFilesTests {
    private let root = URL(string: "https://example.test/webdav")!

    private func multi(_ rows: String...) -> Data {
        Data("<m:multistatus xmlns:m='DAV:'>\(rows.joined())</m:multistatus>".utf8)
    }

    private func response(_ href: String, properties: String, missing: String = "") -> String {
        """
        <m:response><m:href>\(href)</m:href><m:propstat><m:prop>\(properties)</m:prop>
        <m:status>HTTP/1.1 200 OK</m:status></m:propstat><m:propstat><m:prop>\(missing)</m:prop>
        <m:status>HTTP/1.1 404 Not Found</m:status></m:propstat></m:response>
        """
    }

    private let folder = "<m:resourcetype><m:collection/></m:resourcetype>"
    private let file = "<m:resourcetype/>"

    @Test func dateAndSizeRemainRemoteSeparateAndOptional() throws {
        let payload = multi(
            response("/webdav/", properties: folder),
            response("/webdav/a%20%2B.txt", properties: file + """
                <m:getcontentlength>0</m:getcontentlength><m:creationdate>2021-10-15T08:24:09.200+08:00</m:creationdate>
                <m:getlastmodified>Sat, 16 Oct 2021 08:24:09 GMT</m:getlastmodified><m:getetag>"v2"</m:getetag>
                """),
            response("emptydate", properties: file + "<m:creationdate>Mon, 01 Jan 0001 00:00:00 GMT</m:creationdate>", missing: "<m:getcontentlength>42</m:getcontentlength>"),
            response("/webdav/folder/", properties: folder + "<m:getcontentlength>0</m:getcontentlength>"),
            response("/webdav/noniso", properties: file + "<m:creationdate>Sat, 16 Oct 2021 08:24:09 GMT</m:creationdate>"))
        let entries = try DAVFiles.parseListing(payload, directory: root, endpoint: root)
        #expect(entries.count == 4)
        let first = entries[0]
        #expect(first.name == "a +.txt")
        #expect(first.size == 0)
        #expect(first.etag == "\"v2\"")
        let created = try #require(first.createdAt?.timeIntervalSince1970)
        #expect(abs(created - 1_634_257_449.2) < 0.001)
        #expect(first.modifiedAt?.timeIntervalSince1970 == 1_634_372_649)
        #expect(entries[1].size == nil && entries[1].modifiedAt == nil && entries[1].createdAt == nil)
        #expect(entries[2].size == nil && entries[2].isDirectory)
        #expect(entries[3].createdAt == first.modifiedAt)
    }

    @Test func quotaUsesOnlySuccessfulPropertiesAndDoesNotInventCapacity() throws {
        let used = "<m:quota-used-bytes>30</m:quota-used-bytes>"
        let available = "<m:quota-available-bytes>0</m:quota-available-bytes>"
        let payload = multi(response("/webdav/subdir", properties: used), response("/webdav", properties: used + available))
        let quota = try DAVFiles.parseQuota(payload, directory: root, endpoint: root)
        #expect(quota == DAVQuota(used: 30, available: 0))
        #expect(quota.total == 30)
        let missing = try DAVFiles.parseQuota(multi(response("/webdav", properties: used, missing: available)), directory: root, endpoint: root)
        #expect(missing.available == nil && missing.total == nil)
        #expect(DAVQuota(used: Int64.max, available: 1).total == nil)
    }

    @Test func ignoreAdjacentCollectionsExternalURLsAndNonChildren() throws {
        let payload = multi(response("/webdav/", properties: folder), response("/webdav2/leak", properties: file),
            response("https://other.test/webdav/leak", properties: file), response("/webdav/good", properties: file),
            response("/webdav/folder/child", properties: file), response("/webdav/a%2Fb", properties: file),
            response("/webdav/%2E%2E", properties: file), response("/webdav/hidden?token=secret", properties: file))
        let names = try DAVFiles.parseListing(payload, directory: root, endpoint: root).map(\.name)
        #expect(names == ["good"])
    }

    @Test func namesAreEncodedExactlyOnceAndConfinedToTheDirectory() throws {
        let target = try DAVFiles.safeChildURL(endpoint: root, directory: root, name: "云 + #?%.txt")
        #expect(target.lastPathComponent == "云 + #?%.txt")
        #expect(target.query == nil && target.fragment == nil)
        for name in ["..", ".", "x/child", "x\\child", "x\ny", " "] {
            #expect(throws: DAVFileError.invalidName) { try DAVFiles.safeChildURL(endpoint: root, directory: root, name: name) }
        }
        let other = try #require(URL(string: "https://example.test/webdav2"))
        #expect(throws: DAVFileError.invalidPath) { try DAVFiles.safeChildURL(endpoint: root, directory: other, name: "f") }
    }

    @Test func officialNameRulesAffectOnlyNewNamesAt123() throws {
        let official = try #require(URL(string: "https://webdav.123pan.cn/webdav"))
        for symbol in ["?", "|", "<", ">", "*", ":", "/", "\\", "\""] {
            #expect(throws: Pan123WebDAV.NameError.forbidden(symbol)) {
                try DAVFiles.safeChildURL(endpoint: official, directory: official, name: "a" + symbol + "b")
            }
        }
        #expect(throws: Pan123WebDAV.NameError.tooLong) {
            try DAVFiles.safeChildURL(endpoint: official, directory: official, name: String(repeating: "中", count: 256))
        }
        _ = try DAVFiles.safeChildURL(endpoint: official, directory: official, name: "中文 # + %.txt")
        _ = try DAVFiles.safeChildURL(endpoint: root, directory: root, name: "custom?.txt")
        let existing = multi(response("/webdav", properties: folder), response("/webdav/legacy%3F.txt", properties: file))
        #expect(try DAVFiles.parseListing(existing, directory: official, endpoint: official).map(\.name) == ["legacy?.txt"])
    }

    @Test func deleteRefusesRootBeforeOpeningConnection() async {
        let rootEntry = DAVEntry(url: root, name: "root", isDirectory: true, size: nil, createdAt: nil, modifiedAt: nil, etag: nil)
        await #expect(throws: DAVFileError.invalidPath) { try await DAVFiles.delete(endpoint: root, username: "", password: "", entry: rootEntry) }
    }
}
