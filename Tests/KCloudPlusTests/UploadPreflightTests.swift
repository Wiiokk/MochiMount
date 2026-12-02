import Darwin
import Foundation
import Testing
@testable import KCloudPlus

struct UploadPreflightTests {
    private func fixture() throws -> (base: URL, input: URL, root: URL, folder: URL) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let input = base.appendingPathComponent("local"), root = base.appendingPathComponent("cloud")
        let folder = root.appendingPathComponent("目标")
        for dir in [input, folder] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        return (base, input, root, folder)
    }
    private let endpoint = URL(string: ConnectionProfile.defaultEndpoint)!

    @Test func collisionsSuggestCopyAndNestedFilesAreIntact() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let dir = f.input.appendingPathComponent("项目"), nested = dir.appendingPathComponent("附件")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data([1, 2]).write(to: nested.appendingPathComponent("答辩.pdf"))
        try Data([99]).write(to: f.folder.appendingPathComponent("项目"))
        let plan = try await UploadPreflight.inspect(sources: [dir, dir], destination: f.folder, root: f.root, endpoint: endpoint)
        let row = try #require(plan.items.first)
        #expect(plan.items.count == 1 && row.selected && row.fileCount == 1 && row.bytes == 2 && row.name == "项目 (2)")
        let output = try await plan.deliver(row) { }
        #expect(try Data(contentsOf: output.appendingPathComponent("附件/答辩.pdf")) == Data([1, 2]))
        #expect(try Data(contentsOf: f.folder.appendingPathComponent("项目")) == Data([99]))
        #expect(try Data(contentsOf: nested.appendingPathComponent("答辩.pdf")) == Data([1, 2]))
    }

    @Test func nestedUnsupportedItemsNeverLeakIntoDestination() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let group = f.input.appendingPathComponent("Folder")
        try FileManager.default.createDirectory(at: group, withIntermediateDirectories: false)
        let invalid = group.appendingPathComponent("bad?.txt")
        try Data([1]).write(to: invalid)
        try FileManager.default.createSymbolicLink(at: group.appendingPathComponent("alias"), withDestinationURL: invalid)
        let forked = group.appendingPathComponent("forked")
        try Data().write(to: forked)
        let fork = Data([9])
        let added = fork.withUnsafeBytes { setxattr(forked.path, "com.apple.ResourceFork", $0.baseAddress, $0.count, 0, 0) }
        #expect(added == 0)
        let plan = try await UploadPreflight.inspect(sources: [group], destination: f.folder, root: f.root, endpoint: endpoint)
        let row = try #require(plan.items.first)
        #expect(!row.selected && !row.canSelect && row.issues.count == 3)
        await #expect(throws: (any Error).self) { try await plan.deliver(row) { } }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.folder.path).isEmpty)
    }

    @Test func rechecksChangedSourceAndDestinationRace() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let input = f.input.appendingPathComponent("Saved"), output = f.folder.appendingPathComponent("Saved")
        try Data([1]).write(to: input)
        let plan = try await UploadPreflight.inspect(sources: [input], destination: f.folder, root: f.root, endpoint: endpoint)
        let row = try #require(plan.items.first)
        await #expect(throws: (any Error).self) { try await plan.deliver(row) { try Data([9]).write(to: output) } }
        #expect(try Data(contentsOf: output) == Data([9]))
        try FileManager.default.removeItem(at: output)
        try Data([2, 3]).write(to: input)
        await #expect(throws: (any Error).self) { try await plan.deliver(row) { } }
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    @Test func withdrawalOrCancellationAtFinalValidationNeverPublishes() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let input = f.input.appendingPathComponent("note.txt")
        try Data([1]).write(to: input)
        let plan = try await UploadPreflight.inspect(sources: [input], destination: f.folder, root: f.root, endpoint: endpoint)
        let row = try #require(plan.items.first)
        await #expect(throws: CancellationError.self) { try await plan.deliver(row) { throw CancellationError() } }
        await #expect(throws: (any Error).self) { try await plan.deliver(row) { try FileManager.default.removeItem(at: input) } }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.folder.path).isEmpty)
    }

    @Test func protectsFolderReplacementAndAllowsExplicitTopLevelRename() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let input = f.input.appendingPathComponent("invalid?.txt")
        try Data([7]).write(to: input)
        var plan = try await UploadPreflight.inspect(sources: [input], destination: f.folder, root: f.root, endpoint: endpoint)
        #expect(plan.nameProblem(for: plan.items[0]) != nil)
        plan.items[0].name = "valid.txt"
        #expect(plan.nameProblem(for: plan.items[0]) == nil)
        let pending = plan, item = plan.items[0]
        let old = f.root.appendingPathComponent("old")
        await #expect(throws: (any Error).self) {
            try await pending.deliver(item) {
                try FileManager.default.moveItem(at: f.folder, to: old)
                try FileManager.default.createDirectory(at: f.folder, withIntermediateDirectories: false)
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.folder.path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: old.path).isEmpty)
        try FileManager.default.removeItem(at: f.folder)
        try FileManager.default.createSymbolicLink(at: f.folder, withDestinationURL: f.input)
        await #expect(throws: (any Error).self) {
            try await UploadPreflight.inspect(sources: [input], destination: f.folder, root: f.root, endpoint: endpoint)
        }
    }
}
