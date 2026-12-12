import Foundation
import CryptoKit
import Darwin

@main struct InspectorReleaseChecks {
    static func main() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("同名文件")
        let other = dir.appendingPathComponent("同内容副本")
        let bytes = Data("test fixture".utf8)
        try bytes.write(to: file)
        try bytes.write(to: other)
        var original = stat()
        precondition(lstat(file.path, &original) == 0)
        var row = CacheResident(id: UUID().uuidString, path: [file.lastPathComponent], parents: [],
            bytes: 4096, logical: original.st_size, accessed: Date(), state: .candidate, reason: nil,
            token: CacheResident.stamp(original), inspectorIdentity: CacheResident.identity(original))
        func refuses<T>(_ error: CacheReadFailure, _ operation: () throws -> T) throws {
            do { _ = try operation(); fatalError("应拒绝不安全副本") }
            catch let failure as CacheReadFailure { precondition(failure == error) }
        }
        precondition(CacheReadFailure.posix(EACCES) == .permission)
        precondition(CacheReadFailure.posix(EPERM) == .permission)
        var changed = original
        changed.st_ctimespec.tv_nsec ^= 1
        try refuses(.metadataChanged) { try CacheReadProof.checked(row, info: changed, refreshBeforeRead: false) }
        var legacy = row
        legacy.inspectorIdentity = nil
        try refuses(.changed) { try CacheReadProof.checked(legacy, info: changed, refreshBeforeRead: true) }
        row = try CacheReadProof.checked(row, info: changed, refreshBeforeRead: true)
        precondition(row.token == CacheResident.stamp(changed))
        let proof = try CacheReadProof.read(&row, at: file)
        precondition(proof.sha256 == Data(SHA256.hash(data: bytes)) && row.matches(original))
        let different = UploadFingerprint(bytes: proof.bytes, sha256: Data(repeating: 1, count: 32))
        typealias Phase = ProviderUploadCopies.ReleasePhase
        precondition(Phase.preflight.allowsStatus(false))
        precondition(Phase.readBack(proof, proof).allowsStatus(false))
        precondition(!Phase.readBack(proof, nil).allowsStatus(false))
        precondition(!Phase.readBack(proof, different).allowsStatus(false))
        precondition(Phase.readBack(proof, nil).allowsStatus(true))
        var invalid = original
        invalid.st_mtimespec.tv_nsec ^= 1
        try refuses(.changed) { try CacheReadProof.checked(row, info: invalid, refreshBeforeRead: true) }
        invalid = original
        invalid.st_birthtimespec.tv_nsec ^= 1
        try refuses(.changed) { try CacheReadProof.checked(row, info: invalid, refreshBeforeRead: true) }
        var linked = original
        linked.st_nlink += 1
        try refuses(.changed) { try CacheReadProof.checked(row, info: linked, refreshBeforeRead: true) }
        var placeholder = original
        placeholder.st_flags |= UInt32(SF_DATALESS)
        try refuses(.changed) { try CacheReadProof.checked(row, info: placeholder, refreshBeforeRead: true) }
        try refuses(.changed) { try CacheReadProof.read(&row, at: other) }
        let bookmark = try file.bookmarkData(options: [])
        let scoped = try CacheReadProof.authorization(bookmark, for: file)
        precondition(scoped?.standardizedFileURL.pathComponents == file.standardizedFileURL.pathComponents)
        try refuses(.permission) { try CacheReadProof.authorization(bookmark, for: other) }
        try FileManager.default.removeItem(at: file)
        try refuses(.missing) { try CacheReadProof.read(&row, at: file) }
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: other)
        try refuses(.changed) { try CacheReadProof.read(&row, at: file) }
        print("文件信息释放核验通过：时戳刷新与完整复读、占位、硬链接、同内容替换、书签、无权限、缺失及符号链接")
    }
}
