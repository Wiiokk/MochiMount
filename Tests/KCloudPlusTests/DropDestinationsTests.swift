import Foundation
import Testing
@testable import KCloudPlus

struct DropDestinationsTests {
    @Test func favoritesStayInTheActiveDomainAndAccount() throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = temporary.appendingPathComponent("云盘", isDirectory: true)
        let outside = temporary.appendingPathComponent("云盘-其他", isDirectory: true)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: temporary)
            defaults.removePersistentDomain(forName: suite)
        }
        let store = DropDestinations(defaults: defaults)
        for folder in [root, outside] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let folders = (1...4).map { root.appendingPathComponent("资料\($0)", isDirectory: true) }
        for folder in folders { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
        for folder in folders.prefix(3) { try store.add(folder, in: root, account: "one") }
        try store.add(folders[0], in: root, account: "one")
        #expect(store.favorites(for: "one").count == 3)
        #expect(store.favorites(for: "two").isEmpty)
        try store.add(folders[3], in: root, account: "one")
        #expect(store.favorites(for: "one").count == 4)
        #expect(throws: CloudFailure.self) { try store.replaceFavorites([[".."]], account: "one") }
        #expect(store.favorites(for: "one").count == 4)
        let snapshot = store.favorites(for: "one")
        try store.replaceFavorites(snapshot + snapshot, account: "check")
        #expect(store.favorites(for: "check") == snapshot)
        #expect(throws: CloudFailure.self) { try store.add(outside, in: root, account: "two") }
        #expect(throws: CloudFailure.self) { try DropDestinations.folder([".."], in: root) }

        let link = root.appendingPathComponent("跳转")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        #expect(throws: CloudFailure.self) { try store.add(link, in: root, account: "two") }
        try FileManager.default.removeItem(at: folders[0])
        try FileManager.default.createSymbolicLink(at: folders[0], withDestinationURL: outside)
        #expect(throws: CloudFailure.self) { try DropDestinations.folder(["资料1"], in: root) }
        store.remove(["资料1"], account: "one")
        try store.add(folders[3], in: root, account: "one")
        #expect(store.favorites(for: "one").last == ["资料4"])
    }
}
