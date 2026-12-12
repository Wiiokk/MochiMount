import Foundation
import Testing
@testable import KCloudPlus

struct Release10Tests {
    private func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func renameNeverOverwritesAndUndoRequiresSameVersion() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("讲义.txt")
        let b = root.appendingPathComponent("2026-12/讲义_001.txt")
        try Data("hello".utf8).write(to: a)
        let move = TidyChange(before: [a.lastPathComponent], after: ["2026-12", b.lastPathComponent], version: try TidyStamp.read(a))
        try move.perform(in: root, undo: false)
        #expect(try Data(contentsOf: b) == Data("hello".utf8))
        try move.perform(in: root, undo: true)
        try Data("target".utf8).write(to: b)
        #expect(throws: (any Error).self) { try move.perform(in: root, undo: false) }
        #expect(try Data(contentsOf: b) == Data("target".utf8))
        try FileManager.default.removeItem(at: b)
        try move.perform(in: root, undo: false)
        try Data("changed".utf8).write(to: b)
        #expect(throws: (any Error).self) { try move.perform(in: root, undo: true) }
        #expect(!FileManager.default.fileExists(atPath: a.path))
    }

    @Test func refuseParentLinksAndTraversal() throws {
        let root = try scratch(), other = try scratch()
        defer { for dir in [root, other] { try? FileManager.default.removeItem(at: dir) } }
        let a = root.appendingPathComponent("A")
        try Data("test".utf8).write(to: a)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias"), withDestinationURL: other)
        for directory in ["alias", "..", ".", "a/b"] {
            let move = TidyChange(before: ["A"], after: [directory, "B"], version: try TidyStamp.read(a))
            #expect(throws: (any Error).self) { try move.perform(in: root, undo: false) }
        }
        #expect(try Data(contentsOf: a) == Data("test".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: other.path).isEmpty)
    }

    @Test func renamePreviewHandlesDatesAndForbiddenComponents() {
        let date = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 12, hour: 12))
        let entry = DAVEntry(url: URL(fileURLWithPath: "/A.JPG"), name: "A.JPG", isDirectory: false, size: 8,
                             createdAt: nil, modifiedAt: date, etag: nil)
        var naming = TidyNaming(prefix: "旅行_", sequence: true, lower: true, date: true, group: true)
        #expect(naming.output(entry, ordinal: 2) == ["2026-12", "2026-12-12_旅行_A_002.jpg"])
        naming.prefix = "../"
        #expect(naming.output(entry, ordinal: 2) == nil)
    }

    @Test func frozenCopyUnaffectedByReplacingOriginal() async throws {
        let root = try scratch(), id = UUID()
        defer { try? FileManager.default.removeItem(at: root); QueueSnapshot.release(id) }
        let source = root.appendingPathComponent("A.txt")
        try Data("first".utf8).write(to: source)
        let (copy, bytes) = try await QueueSnapshot.freeze(source, id: id)
        try Data("later".utf8).write(to: source)
        #expect(bytes == 5)
        #expect(try Data(contentsOf: copy) == Data("first".utf8))
        QueueSnapshot.release(id)
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        #expect(try Data(contentsOf: source) == Data("later".utf8))
    }

    @Test func nightWindowAndDailyBudgetIncludeBoundaries() throws {
        let cal = Calendar(identifier: .gregorian)
        func allowed(_ hour: Int, _ size: Int64?, _ used: Int64 = 0) -> Bool {
            let time = cal.date(from: DateComponents(year: 2026, month: 12, day: 12, hour: hour))!
            return QueuePlanning.ready(bytes: size, used: used, cap: 1, night: true, now: time, calendar: cal) == nil
        }
        #expect(allowed(23, 1_000_000_000))
        #expect(allowed(6, nil))
        #expect(!allowed(7, nil))
        #expect(!allowed(22, 1_000_000_000))
        #expect(allowed(7, 999_999_999))
        #expect(!allowed(2, 1, 1_000_000_000))
        #expect(QueuePlanning.estimate(9, speed: .nan) == nil)
        #expect(QueuePlanning.estimate(120, speed: 2) == "1 分钟")
    }

    @Test func truncatedLedgerLoadsCheckpointWithoutReplayingIt() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("history.json")
        let id = UUID()
        let data = try JSONSerialization.data(withJSONObject: [["id": id.uuidString, "account": "a", "name": "sample",
            "state": "running", "bytesDone": 6, "isFinder": false, "direction": "upload", "date": 0, "message": ""]])
        let jobs = try JSONDecoder().decode([CloudTransferItem].self, from: data)
        try TransferLedger.write(jobs, to: file)
        try TransferLedger.write([], to: file)
        try Data("[{".utf8).write(to: file)
        let result = TransferLedger.load(file)
        #expect(result.items.first?.id == id)
        #expect(result.items.first?.state == .paused)
        #expect(!result.notice.isEmpty)
        let copy = try #require(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.contains(".damaged-") })
        #expect(try Data(contentsOf: copy) == Data("[{".utf8))
    }
}
