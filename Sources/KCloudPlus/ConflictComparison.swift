import Darwin
import Foundation

enum ConflictSide: Int, CaseIterable, Identifiable {
    case original, copy
    var id: Self { self }
    var title: String { self == .original ? tr("云端原件") : tr("本机更改的冲突副本") }
    var symbol: String { self == .original ? "cloud" : "doc.on.doc" }
    func url(in locations: ConflictLocations) -> URL? { self == .original ? locations.original : locations.copy }
}

struct ConflictFileInfo {
    let entry: DAVEntry?
    let message: String?

    static func inspect(_ url: URL?, using credentials: DAVAccessCredentials) async -> Self {
        guard let url else { return Self(entry: nil, message: tr("访达记录中的文件已移走或不可用。")) }
        do {
            guard let file = try await DAVFiles.metadata(at: url, credentials: credentials, timeout: 18), !file.isDirectory else {
                return Self(entry: nil, message: tr("云端已找不到这份文件。"))
            }
            return Self(entry: file, message: nil)
        } catch { return Self(entry: nil, message: error.localizedDescription) }
    }
}

/// A temporary immutable copy for Quick Look or an explicitly requested export.
final class ConflictSnapshot {
    private let directory: URL
    let file: URL

    init(name: String) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("MochiMount-compare-" + UUID().uuidString, isDirectory: true)
        // Use our own basename; the extension is useful to Quick Look.
        let ext = (name as NSString).pathExtension
        let safeExtension = ext.utf8.count <= 32 && ext.unicodeScalars.allSatisfy(CharacterSet.alphanumerics.contains)
        let filename = safeExtension && !ext.isEmpty ? tr("版本预览.") + ext : tr("版本预览")
        file = directory.appendingPathComponent(filename)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    static func sameRevision(_ first: DAVEntry, _ other: DAVEntry?) -> Bool {
        guard let other, !first.isDirectory, !other.isDirectory, first.url == other.url, first.size == other.size,
              first.etag == other.etag, first.modifiedAt == other.modifiedAt else { return false }
        return first.etag?.isEmpty == false || first.modifiedAt != nil
    }

    static func read(_ expected: DAVEntry, using credentials: DAVAccessCredentials) async throws -> ConflictSnapshot {
        try DAVFiles.validateTarget(expected.url, under: credentials.endpoint)
        let live = try await DAVFiles.metadata(at: expected.url, credentials: credentials, timeout: 18)
        guard sameRevision(expected, live) else { throw FileCacheError.remoteChanged }
        let snapshot = try ConflictSnapshot(name: expected.name)
        try await LocalCacheDownload.fetch(expected, credentials: credentials, to: snapshot.file) { _, _ in }
        try Task.checkCancellation()
        let after = try await DAVFiles.metadata(at: expected.url, credentials: credentials, timeout: 18)
        guard sameRevision(expected, after) else { throw FileCacheError.remoteChanged }
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: snapshot.file.path)
        return snapshot
    }

    /// Stage the finished file on the destination filesystem before an exclusive rename.
    /// This also protects a file that appears while the save panel or a download is open.
    func saveNewFile(at target: URL, canCommit: () async throws -> Void) async throws {
        let scoped = target.startAccessingSecurityScopedResource()
        defer { if scoped { target.stopAccessingSecurityScopedResource() } }
        let manager = FileManager.default
        let staging = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
        defer { try? manager.removeItem(at: staging) }
        let copy = staging.appendingPathComponent(UUID().uuidString)
        try manager.copyItem(at: file, to: copy)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
        try await canCommit()
        try Task.checkCancellation()
        guard renamex_np(copy.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
            let error = errno
            if error == EEXIST { throw CloudFailure(tr("该位置已有同名文件，请另选一个新名称。")) }
            throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
        }
    }
}
